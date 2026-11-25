# Mochi Repositories app
# Copyright © 2026 Mochisoft OÜ
# SPDX-License-Identifier: AGPL-3.0-only
# This file is part of Mochi, licensed under the GNU AGPL v3 with the
# Mochi Application Interface Exception - see license.txt and license-exception.md.

# Coerce a broadcast field to an integer however it arrived: the live path
# carries CBOR int64, but the broadcast log replays JSON, where the value may be
# a float or a numeric string.
def broadcast_integer(value, fallback=0):
    kind = type(value)
    if kind == "int":
        return value
    if kind == "float":
        return int(value)
    if kind == "string" and mochi.text.valid(value, "integer"):
        return int(value)
    return fallback

def remote_error(a, response, code=502):
    # Both fields are peer-supplied. a.error.label takes an integer status and
    # a string key, and a status outside the error range would answer as if
    # the request had succeeded, so anything else falls back to the default.
    status = broadcast_integer(response.get("code"), code)
    if status < 400 or status > 599:
        status = code
    # To every client of this server 401 means the caller's own session has
    # ended, and a peer's answer says nothing about that session.
    if status == 401:
        status = 502
    key = response.get("error")
    if type(key) != "string" or not key:
        key = "errors.remote"
    if response.get("transport"):
        mochi.log.info("Remote transport error: %s", key)
        a.error.label(status, "errors.remote")
    else:
        # The remote sends a stable label key; localise it in the caller's language.
        a.error.label(status, key)

def database_upgrade(version):
    if version == 2:
        # Drop the broadcast tables left in the app data DB when broadcast state
        # moved to the per-app system DB - stale copies mislead diagnosis.
        for table in ["sequence", "log", "acknowledged", "received"]:
            mochi.db.execute("drop table if exists " + table)
    if version == 3:
        # Directory subscriptions stored the bare peer id where share links
        # and pasted URLs stored p2p/<peer> and https://host; give the bare
        # ids the p2p/ prefix registration_send pins on.
        for row in mochi.db.rows("select id, server from repositories where owner=0 and server!=''") or []:
            if mochi.text.valid(row["server"], "peer"):
                mochi.db.execute("update repositories set server=? where id=?", "p2p/" + row["server"], row["id"])
    if version == 4:
        # "+" decides before "*", so "+" given no access on a repository
        # anyone may read kept every signed-in non-member out while anyone
        # signed out read it: its rules go (access_widen). A group's no access
        # is already the single "*" deny core takes as a veto.
        for row in mochi.db.rows("select id from repositories where owner=1") or []:
            access_widen(row["id"])

# Database schema
def database_create():
    mochi.db.execute("""
        create table repositories (
            id text primary key not null,
            name text not null default '',
            path text not null default '',
            description text not null default '',
            default_branch text not null default 'main',
            size integer not null default 0,
            owner integer not null default 1,
            server text not null default '',
            fingerprint text not null default '',
            created text not null default '',
            updated text not null default ''
        )
    """)
    mochi.db.execute("create index repositories_name on repositories(name)")
    mochi.db.execute("create index repositories_path on repositories(path)")
    mochi.db.execute("create index repositories_owner on repositories(owner)")
    mochi.db.execute("create index repositories_fingerprint on repositories(fingerprint)")

    # Subscribers table - tracks who subscribes to local repositories
    mochi.db.execute("""
        create table subscribers (
            repository text not null,
            id text not null,
            name text not null default '',
            subscribed integer not null,
            primary key (repository, id)
        )
    """)
    mochi.db.execute("create index subscribers_id on subscribers(id)")

def valid_sha(s):
    # Full SHAs only: core's git_resolve_ref pads a short SHA into a hash that
    # matches nothing, so an abbreviated one 404s instead of resolving.
    if len(s) != 40:
        return False
    for c in s.elems():
        if c not in "0123456789abcdefABCDEF":
            return False
    return True

# Validate path: lowercase alphanumeric + hyphens, 1-100 chars, no leading/trailing hyphens
def valid_path(p):
    if len(p) < 1 or len(p) > 100:
        return False
    allowed = "abcdefghijklmnopqrstuvwxyz0123456789-"
    for c in p.elems():
        if c not in allowed:
            return False
    if p[0] == "-" or p[-1] == "-":
        return False
    return True

# Validate git ref: alphanumeric, hyphens, dots, slashes, underscores, 1-256 chars
def valid_ref(r):
    if len(r) < 1 or len(r) > 256:
        return False
    allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._/"
    for c in r.elems():
        if c not in allowed:
            return False
    if ".." in r:
        return False
    return True

# The default branch a client should browse. The stored column is seeded 'main'
# at creation, before any push, so on a repository whose first push named
# anything else it names a branch that never existed; core repoints HEAD on that
# push, so git is what knows. The column still wins when it names a branch that
# exists - that is the owner's explicit choice. A replica holds no local
# repository to ask, so its synced value is all there is.
def repo_branch_default(repo):
    stored = repo.get("default_branch", "") or "main"
    if repo.get("server", ""):
        return stored
    branches = mochi.git.branches(repo["id"])
    if not branches:
        return stored
    if stored in [b["name"] for b in branches]:
        return stored
    return mochi.git.branch.default.get(repo["id"]) or stored

# Validate a metadata field from a subscribed repository's owner, a remote peer:
# path in particular is pasted into a shell via the clone command. Returns
# fallback when the value fails the owner-side rule.
# Read a text field from a peer-supplied payload. A non-string returns the
# fallback so the caller's own validation rejects it; len(), .split() or
# concatenation on a dict or an integer would abort the whole handler instead.
def event_text(e, field, fallback=""):
    value = e.content(field, fallback)
    if type(value) != "string":
        return fallback
    return value

# Ceiling on subscribers per repository. A world-readable repository carries
# the "*" read grant, so the access check in event_subscribe passes for any
# identity on the network and every stored row is fanned out on each
# broadcast. Generous enough that no real subscriber base reaches it, low
# enough that the row count cannot be driven up without bound.
subscribers_maximum = 10000

# Minimum gap between archive builds for one repository. action_archive is
# public, so an anonymous caller can ask for a full archive of any ref in any
# of three formats, and each request rebuilds one from scratch.
archive_age = 10

# Minimum gap between unsubscribe replies to one sender - see unsubscribe_stale.
unsubscribe_stale_age = 3600

def remote_field(field, value, fallback):
    if type(value) != "string":
        return fallback
    if field == "name":
        if mochi.text.valid(value, "name") and len(value) <= 100:
            return value
    elif field == "path":
        if valid_path(value):
            return value
    elif field == "description":
        if len(value) <= 2000:
            return value
    elif field == "default_branch":
        # The owner requires the branch to exist; a subscriber holds no clone to
        # check against, so ref syntax is as far as it can go.
        if valid_ref(value):
            return value
    return fallback

# Build a filename-safe label for an archive: tag/branch name when the ref is a
# name (so users see "repo-v1.0.zip"), short commit SHA when the ref is a raw
# hash or HEAD. Slashes in names are flattened to hyphens.
def archive_label(ref, sha):
    if ref == "HEAD" or ref == "" or valid_sha(ref):
        return sha[:7]
    return ref.replace("/", "-")

# Sanitise a peer-supplied Content-Disposition filename. net/http strips CR and
# LF from header values but not double quotes, so a hostile owner could
# otherwise close the quoted parameter and pick the saved name and extension.
def safe_filename(name, fallback):
    out = ""
    for c in str(name).elems():
        if c in '"\\/':
            continue
        if ord(c) < 32 or ord(c) == 127:
            continue
        out += c
    out = out.strip()
    if not out:
        return fallback
    return out[:100]

# No branches and no tags: a missing tree is then the normal answer rather
# than a bad ref.
def repository_empty(repo_id):
    return not mochi.git.branches(repo_id) and not mochi.git.tags(repo_id)

# What the server column of a subscribed repository may hold: the owner's peer
# as p2p/<peer>, or the base URL a pasted link named - see action_subscribe.
def valid_server(server):
    if server.startswith("p2p/"):
        return mochi.text.valid(server[4:], "peer")
    if not server.startswith("http://") and not server.startswith("https://"):
        return False
    return len(server) <= 256 and mochi.text.valid(server, "url")

# Resolve a ref and file path from a combined path like "feature/hello-world/src/main.ts".
# Tries progressively longer prefixes as git refs until one matches.
def resolve_ref(repo_id, combined):
    if not combined:
        return ("HEAD", "")
    parts = combined.split("/")
    # Stop past valid_ref's 256-character ceiling before paying for the join: no
    # longer prefix can be a ref, and unbounded joins made a long request path
    # quadratic (a 1MB path ran to the Starlark timeout).
    length = 0
    for i in range(1, len(parts) + 1):
        length += len(parts[i - 1])
        if i > 1:
            length += 1
        if length > 256:
            break
        candidate = "/".join(parts[:i])
        if not valid_ref(candidate):
            continue
        root = mochi.git.tree(repo_id, candidate, "")
        if root != None:
            return (candidate, "/".join(parts[i:]))
    # No valid ref found; return full path as ref (will produce a proper error later)
    return (combined, "")

# Action: Get class info - returns list of repositories for class context
def action_info_class(a):
    is_logged_in = a.user and a.user.identity
    if is_logged_in:
        # Logged-in users see all repositories (owned + subscribed). This
        # database is the caller's own on every route, hosted domain included:
        # core resolves the owner to the authenticated user for a class-level
        # request, so every row is theirs or one they subscribed to.
        repos = mochi.db.rows("select id, name, path, description, default_branch, size, owner, server, created, updated from repositories")
    else:
        # Anonymous users see only local repositories with public read access.
        # access-ok: the rows are the route owner's own (owner=1), and each is kept below only if allowed(None, id, "read")
        repos = mochi.db.rows("select id, name, path, description, default_branch, size, owner, server, created, updated from repositories where owner=1")
        if repos:
            visible = []
            for repo in repos:
                if allowed(None, repo["id"], "read"):
                    visible.append(repo)
            repos = visible

    # Add fingerprint to each repository
    if repos:
        for repo in repos:
            repo["fingerprint"] = mochi.entity.fingerprint(repo["id"])

    return {"data": {"entity": False, "repositories": repos or []}}

# Helper: Get repository from route parameter
# Route parameter may be fingerprint or entity ID - resolve to entity ID first
def get_repo(a):
    repo_param = a.input("repository")
    if not repo_param:
        return None

    # First try to find directly by ID
    repo = mochi.db.row("select * from repositories where id = ?", repo_param)
    if repo:
        return repo

    # Try to find by fingerprint
    repo = mochi.db.row("select * from repositories where fingerprint = ?", repo_param)
    return repo

# A subscribed copy (owner=0) is the caller's row for someone else's
# repository, and nothing administers or writes a repository through one. On a
# route the owner's server resolves, the owner's access rules and git data sit
# under the action, so a row made by subscribing would otherwise be all that
# stood between a reader and both.
def subscribed(repo):
    return repo.get("owner", 1) == 0

# Idle time without metadata from a subscribed repository's owner before the
# next view re-subscribes (the owner may have pruned us). Matches core's
# broadcast_log_age; seen advances on touch() and on every applied broadcast.
idle_resync_age = 7 * 86400

# Re-subscribe with the owner when no metadata has arrived within
# idle_resync_age. event_subscribe is idempotent; touch() throttles to once per
# window so a dead owner is not re-poked on every view.
def maybe_resubscribe(a, repo_id):
    user_id = a.user.identity.id if a.user else None
    if not user_id:
        return
    row = mochi.db.row("select server from repositories where id=? and owner=0", repo_id)
    if not row:
        return
    if mochi.time.now() - mochi.broadcast.seen(repo_id) <= idle_resync_age:
        return
    registration_send(row["server"], headers(user_id, repo_id, "subscribe"), {"name": a.user.identity.name})
    mochi.broadcast.touch(repo_id)

# A repository this database holds no row for. mochi.db is the CALLER's database
# (core's principal_storage), so a repository someone else owns is simply absent
# from it - which is why a signed-in visitor used to get 404 where an anonymous
# one, who reads the owner's database, saw a public repository fine.
#
# Ask the owner over the same P2P path a subscribed repository already uses. No
# peer argument: core routes a local entity itself. This grants nothing new -
# the owner's event_* handler runs with the owner's storage and applies its own
# mochi.access.check, so a private repository stays refused.
#
# Deliberately NOT folded into get_repo: the write actions call that too, and a
# proxied row there would have them editing something this account does not hold.
#
# Bounded to callers on THIS server, and that is the intended bound. a.entity is
# core's resolution of the URL's entity segment, which reads this server's own
# entities table and never the directory, so a repository hosted elsewhere does
# not route here at all and proxy_entity returns None. Reaching one is what
# action_subscribe is for: the owner shares mochi://<peer>/<repository>, or the
# id alone and the peer comes from the directory. Do not "fix" the 404 by
# resolving the segment through the directory - that would change entity routing
# for every app to serve a URL no client builds.
def proxy_entity(a):
    entity = a.entity
    if entity and entity.get("class") == "repository":
        return entity["id"]
    return None

# PARTS
#
# Core decodes at most 10,000 elements in one array and 100 MB on one stream,
# each read within 30 seconds, so a repository's refs, branches or tags cannot
# travel as one reply once there are enough of them. A request carrying `part`
# (a cursor: the list, and the name of the last item already sent) is answered
# with at most PART_ROWS items and about PART_BYTES bytes in name order, and
# `next` naming the cursor of the part after it. The last part carries no
# `next`. A request without `part` gets the whole list, as owners before parts
# answered every one, and a requester takes a reply without the `part` echo as
# whole.
PART_ROWS = 1000
PART_BYTES = 8388608
# The most parts a requester follows: core allows an app 600 remote calls a
# minute to one target.
PART_PARTS = 500
# The item each list is named and ordered by.
PART_KEYS = {"refs": "full", "branches": "name", "tags": "name"}
# The most bytes a cursor key holds: a ref's name, which git's protocol carries
# in one pkt-line of at most 65,520 bytes, so no ref a repository can hold is
# longer.
PART_KEY = 65536
# The seconds a requester spends gathering a list's parts, well under the time
# limit of the action it runs in, and the most bytes it holds across them: what
# one whole reply could carry before parts. Past either it refuses the list.
PART_TIME = 60
PART_GATHERED = 104857600

# part_cursor(value, name) -> bool: whether value is a cursor into list name.
def part_cursor(value, name):
    if type(value) != "dict" or len(value) != 2 or value.get("list") != name:
        return False
    after = value.get("after")
    if type(after) not in ["list", "tuple"] or len(after) > 1:
        return False
    for key in after:
        if type(key) != "string" or len(key) > PART_KEY:
            return False
    return True

# part_slice(items, name, part) -> (items, next): the part of a list from the
# cursor on, and the cursor of the part after it, or None after the last.
def part_slice(items, name, part):
    key = PART_KEYS[name]
    after = part["after"][0] if part["after"] else None
    out = []
    size = 0
    for item in sorted(items or [], key=lambda i: i.get(key) or ""):
        if after != None and (item.get(key) or "") <= after:
            continue
        cost = 64 + len(item.get(key) or "") + len(item.get("message") or "")
        if out and (len(out) >= PART_ROWS or size + cost > PART_BYTES):
            return out, {"list": name, "after": [out[-1].get(key) or ""]}
        out.append(item)
        size += cost
    return out, None

# part_gather(repo_id, event, content, peer, name) -> the owner's reply to event
# with list name holding every item, asked for part by part; or an error reply.
# A list that stopped short, ran past PART_TIME or held more than PART_GATHERED
# bytes is an error, never a short list.
def part_gather(repo_id, event, content, peer, name):
    items = []
    part = {"list": name, "after": []}
    first = None
    started = mochi.time.now()
    held = 0
    for _ in range(PART_PARTS):
        if first != None and mochi.time.now() - started >= PART_TIME:
            return {"error": "errors.remote", "code": 502}
        reply = mochi.remote.request(repo_id, "repositories", event, dict(content, part=part), peer)
        if type(reply) != "dict" or reply.get("error"):
            if first == None and type(reply) == "dict":
                return reply
            return {"error": "errors.remote", "code": 502}
        if reply.get("part") == None:
            if first == None:
                return reply
            return {"error": "errors.remote", "code": 502}
        value = reply.get(name)
        if type(value) not in ["list", "tuple"] or len(value) > PART_ROWS:
            return {"error": "errors.remote", "code": 502}
        held += len(str(reply))
        if held > PART_GATHERED:
            return {"error": "errors.remote", "code": 502}
        items.extend(value)
        if first == None:
            first = reply
        part = reply.get("next")
        if part == None:
            whole = dict(first)
            whole.pop("part", None)
            whole.pop("next", None)
            whole[name] = items
            return whole
        if not part_cursor(part, name):
            return {"error": "errors.remote", "code": 502}
    return {"error": "errors.remote", "code": 502}

def proxy_read(a, event, payload={}):
    repo_id = proxy_entity(a)
    if not repo_id:
        return a.error.label(404, "errors.repository_not_found")
    body = {"repository": repo_id}
    for key in payload:
        body[key] = payload[key]
    if event in PART_KEYS:
        response = part_gather(repo_id, event, body, None, event)
    else:
        response = mochi.remote.request(repo_id, "repositories", event, body)
    if not response or response.get("error"):
        return remote_error(a, response or {"code": 404, "error": "errors.repository_not_found"})
    return {"data": response}

# The page shape for a proxied repository. Not "remote": that flag means "I hold
# a subscribed copy" and drives the Unsubscribe button, which would refuse here.
def proxy_info(a):
    repo_id = proxy_entity(a)
    if not repo_id:
        return a.error.label(404, "errors.repository_not_found")
    response = mochi.remote.request(repo_id, "repositories", "info", {"repository": repo_id})
    if not response or response.get("error"):
        return remote_error(a, response or {"code": 404, "error": "errors.repository_not_found"})
    return {"data": {
        "entity": True,
        "id": repo_id,
        "fingerprint": mochi.entity.fingerprint(repo_id),
        "name": remote_field("name", response.get("name"), ""),
        "path": remote_field("path", response.get("path"), ""),
        "description": remote_field("description", response.get("description"), ""),
        "default_branch": remote_field("default_branch", response.get("default_branch"), "main"),
        "size": 0,
        "created": "",
        "updated": "",
        "allow_read": True,
        "privacy": "public",
        "isAdmin": False,
        "owner": 0,
        "server": "",
        "remote": False,
    }}

# Action: Get entity info - returns repository details for entity context
def action_info_entity(a):
    repo = get_repo(a)
    if not repo:
        return proxy_info(a)

    # Public route: an anonymous request runs as the owner, so the gate has to
    # be explicit or any fingerprint reads private metadata.
    if not check_read_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    # Check if this is a subscribed remote repository
    is_remote = repo.get("owner", 1) == 0
    server = repo.get("server", "")

    if is_remote:
        # Re-establish with the owner if this subscription has gone idle.
        maybe_resubscribe(a, repo["id"])
        # Fetch live data from remote server (peer=None uses directory lookup)
        peer = mochi.remote.peer(server) if server else None
        response = mochi.remote.request(repo["id"], "repositories", "info", {"repository": repo["id"]}, peer)
        if not response.get("error"):
            name = remote_field("name", response.get("name"), repo["name"])
            path = remote_field("path", response.get("path"), repo.get("path", ""))
            description = remote_field("description", response.get("description"), repo["description"])
            default_branch = remote_field("default_branch", response.get("default_branch"), repo["default_branch"])

            # Update cached data
            mochi.db.execute("""
                update repositories set name = ?, path = ?, description = ?, default_branch = ?, updated = ?
                where id = ?
            """, name, path, description, default_branch,
                response.get("updated", repo["updated"]), repo["id"])

            return {"data": {
                "entity": True,
                "id": repo["id"],
                # Derived from the entity id we already hold: the fingerprint is
                # what subscribers route and clone through, so the peer does not
                # get to choose it.
                "fingerprint": mochi.entity.fingerprint(repo["id"]),
                "name": name,
                "path": path,
                "description": description,
                "default_branch": default_branch,
                "size": repo["size"],
                "created": repo["created"],
                "updated": repo["updated"],
                "allow_read": True,
                "privacy": "public",
                "isAdmin": False,
                "owner": 0,
                "server": server,
                "remote": True,
            }}

        # Fall back to cached data if remote is unavailable
        return {"data": {
            "entity": True,
            "id": repo["id"],
            "fingerprint": mochi.entity.fingerprint(repo["id"]),
            "name": repo["name"],
            "path": repo.get("path", ""),
            "description": repo["description"],
            "default_branch": repo["default_branch"],
            "size": repo["size"],
            "created": repo["created"],
            "updated": repo["updated"],
            "allow_read": True,
            "privacy": "public",
            "isAdmin": False,
            "owner": 0,
            "server": server,
            "remote": True,
        }}

    # Get entity privacy setting
    entity_info = mochi.entity.info(repo["id"])
    privacy = entity_info["privacy"] if entity_info else "private"

    # Check if public read access is enabled
    allow_read = False
    access = mochi.access.list.resource("repository/" + repo["id"])
    if access:
        for entry in access:
            if entry.get("subject") == "*" and entry.get("operation") == "read" and entry.get("grant") == 1:
                allow_read = True
                break

    # Who may write to a branch is the owner's setting, shown only to them.
    admin = check_admin_access(a, repo["id"])

    return {"data": {
        "entity": True,
        "id": repo["id"],
        "fingerprint": mochi.entity.fingerprint(repo["id"]),
        "name": repo["name"],
        "path": repo.get("path", ""),
        "description": repo["description"],
        "default_branch": repo_branch_default(repo),
        "size": repo["size"],
        "created": repo["created"],
        "updated": repo["updated"],
        "allow_read": allow_read,
        "privacy": privacy,
        "writers": mochi.git.writers.get(repo["id"]) if admin else "",
        "isAdmin": admin,
        "owner": 1,
        "server": "",
        "remote": False,
    }}

# Action: Create repository
def action_create(a):
    name = a.input("name")
    path = a.input("path", "")
    description = a.input("description", "")
    allow_read = a.input("allow_read", "true") != "false"
    privacy = a.input("privacy", "public")

    if not name:
        return a.error.label(400, "errors.name_is_required")

    # Same check action_rename applies: the two disagreed, so a name refused on
    # rename could be set at creation. It also feeds the archive filename.
    if not mochi.text.valid(name, "name"):
        return a.error.label(400, "errors.invalid_name")

    if len(name) > 100:
        return a.error.label(400, "errors.name_is_too_long_max_100_characters")

    if not path:
        return a.error.label(400, "errors.path_is_required")

    if not valid_path(path):
        return a.error.label(400, "errors.path_must_be_lowercase_letters_numbers_and_hyphens_1_100_cha")

    if description and len(description) > 2000:
        return a.error.label(400, "errors.description_too_long")

    # mochi.entity.create raises on any other value, which answered 500.
    if not mochi.text.valid(privacy, "privacy"):
        return a.error.label(400, "errors.invalid_privacy")

    # Check for duplicate name
    existing = mochi.db.row("select id from repositories where name = ?", name)
    if existing:
        return a.error.label(400, "errors.a_repository_with_that_name_already_exists")

    # Check for duplicate path
    existing_path = mochi.db.row("select id from repositories where path = ?", path)
    if existing_path:
        return a.error.label(400, "errors.repository_path_taken")

    # Create entity (privacy controls directory listing)
    entity_id = mochi.entity.create("repository", name, privacy, "")
    if not entity_id:
        return a.error.label(500, "errors.failed_to_create_entity")

    # Initialize git repository
    result = mochi.git.init(entity_id)
    if not result:
        mochi.entity.delete(entity_id)
        return a.error.label(500, "errors.failed_to_initialize_git_repository")

    # Re-check uniqueness after the slow entity/git work: name and path are not
    # unique indexes (a failing insert would abort with nothing to clean up), so
    # a concurrent create can only be caught by looking again.
    if mochi.db.exists("select 1 from repositories where name = ?", name):
        mochi.git.delete(entity_id)
        mochi.entity.delete(entity_id)
        return a.error.label(400, "errors.a_repository_with_that_name_already_exists")
    if mochi.db.exists("select 1 from repositories where path = ?", path):
        mochi.git.delete(entity_id)
        mochi.entity.delete(entity_id)
        return a.error.label(400, "errors.repository_path_taken")

    # Create database record
    now = mochi.time.now()
    fp = mochi.entity.fingerprint(entity_id) or ""
    mochi.db.execute("""
        insert into repositories (id, name, path, description, default_branch, fingerprint, created, updated)
        values (?, ?, ?, ?, 'main', ?, ?, ?)
    """, entity_id, name, path, description, fp, now, now)

    # Set up access control
    if a.user and a.user.identity:
        mochi.access.allow(a.user.identity.id, "repository/" + entity_id, "*", a.user.identity.id)

    # Public read access (allow anyone to read)
    if allow_read:
        mochi.access.allow("*", "repository/" + entity_id, "read", a.user.identity.id if a.user else "")

    fingerprint = mochi.entity.fingerprint(entity_id)
    return {"data": {"id": entity_id, "fingerprint": fingerprint, "name": name, "path": path, "url": "/" + fingerprint}}

# Action: Update repository settings
def action_settings_set(a):
    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")
    if subscribed(repo):
        return a.error.label(403, "errors.access_denied")

    if not check_write_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    path = a.input("path")
    description = a.input("description")
    default_branch = a.input("default_branch")
    allow_read = a.input("allow_read")
    privacy = a.input("privacy")
    writers = a.input("writers")

    # Changing public-read access or directory privacy is an access-control
    # change, reserved for admins (as in action_access_set), and so are who may
    # write to a branch and which branch is the default: core takes both from
    # the owner alone, since with writers "creator" the default branch is the
    # owner's. Write access alone covers path and description.
    if (allow_read in ("true", "false") or privacy in ("public", "private") or default_branch or writers) and not check_admin_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    if writers and writers not in ("access", "creator"):
        return a.error.label(400, "errors.invalid_data")
    if description and len(description) > 2000:
        return a.error.label(400, "errors.description_too_long")

    updates = []
    params = []

    if path:
        if not valid_path(path):
            return a.error.label(400, "errors.path_must_be_lowercase_letters_numbers_and_hyphens_1_100_cha")
        existing = mochi.db.row("select id from repositories where path = ? and id != ?", path, repo["id"])
        if existing:
            return a.error.label(400, "errors.repository_path_taken")
        updates.append("path = ?")
        params.append(path)

    if a.input("description") != None:
        updates.append("description = ?")
        params.append(description)

    if default_branch:
        # Verify branch exists
        branches = mochi.git.branches(repo["id"])
        branch_names = [b["name"] for b in branches] if branches else []
        if default_branch not in branch_names:
            return a.error.label(400, "errors.branch_does_not_exist")
        updates.append("default_branch = ?")
        params.append(default_branch)
        mochi.git.branch.default.set(repo["id"], default_branch)

    if updates:
        updates.append("updated = ?")
        params.append(mochi.time.now())
        params.append(repo["id"])
        mochi.db.execute("update repositories set " + ", ".join(updates) + " where id = ?", *params)

        # Broadcast update to subscribers: a subscribed copy was refused above
        updated_repo = mochi.db.row("select * from repositories where id = ?", repo["id"])
        if updated_repo:
            broadcast_update(updated_repo)

    # Update public read access
    owner_id = a.user.identity.id if a.user and a.user.identity else ""
    if allow_read == "true":
        mochi.access.allow("*", "repository/" + repo["id"], "read", owner_id)
        access_widen(repo["id"])
    elif allow_read == "false":
        mochi.access.deny("*", "repository/" + repo["id"], "read", owner_id)

    # Update entity privacy (directory listing)
    if privacy in ["public", "private"]:
        mochi.entity.update(repo["id"], privacy=privacy)

    if writers:
        mochi.git.writers.set(repo["id"], writers)

    return {"data": {"success": True}}

# Action: Rename repository
def action_rename(a):
    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")
    if subscribed(repo):
        return a.error.label(403, "errors.access_denied")

    if not check_admin_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    name = a.input("name")
    if not name or not mochi.text.valid(name, "name"):
        return a.error.label(400, "errors.invalid_name")

    if len(name) > 100:
        return a.error.label(400, "errors.name_is_too_long_max_100_characters")

    # action_create refuses a duplicate name twice over; renaming re-created the
    # collision it exists to prevent.
    if mochi.db.exists("select 1 from repositories where name=? and id!=?", name, repo["id"]):
        return a.error.label(400, "errors.a_repository_with_that_name_already_exists")

    # Update entity (handles directory, network publishing)
    mochi.entity.update(repo["id"], name=name)

    # Update local database
    mochi.db.execute("update repositories set name=?, updated=? where id=?", name, mochi.time.now(), repo["id"])

    # Broadcast update to subscribers
    updated_repo = mochi.db.row("select * from repositories where id=?", repo["id"])
    if updated_repo:
        broadcast_update(updated_repo)

    return {"data": {"success": True}}

# Action: Delete repository
def action_delete(a):
    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")
    if subscribed(repo):
        return a.error.label(403, "errors.access_denied")

    if not check_admin_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    # Unconditional: a subscribed copy is refused above and check_admin_access
    # passes only the entity's owner, so only an owned repository reaches here.
    broadcast_deleted(repo)

    # Delete subscribers
    mochi.db.execute("delete from subscribers where repository = ?", repo["id"])

    # Delete git repository
    mochi.git.delete(repo["id"])

    # Revoke every rule naming this repository: the owner's "*" and, on a
    # public one, the wildcard read that action_create wrote, plus anything the
    # Access tab added since. Without this the rules outlive the resource.
    resource = "repository/" + repo["id"]
    for rule in mochi.access.list.resource(resource) or []:
        subject = rule.get("subject", "")
        if subject:
            for op in ["read", "write", "*"]:
                mochi.access.revoke(subject, resource, op)

    # Delete database record
    mochi.db.execute("delete from repositories where id = ?", repo["id"])

    # Likewise unconditional - see above.
    mochi.entity.delete(repo["id"])

    return {"data": {"success": True}}

# Action: List access
def action_access_list(a):
    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")

    if not check_write_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    # Get owner - if we own this entity, use current user's info
    owner = None
    if mochi.entity.get(repo["id"]):
        if a.user and a.user.identity:
            owner = {"id": a.user.identity.id, "name": a.user.identity.name}

    resource = "repository/" + repo["id"]
    rules = mochi.access.list.resource(resource)

    # Resolve names for rules and mark owner
    filtered_rules = []
    for rule in rules or []:
        subject = rule.get("subject", "")
        # Mark owner rules
        if owner and subject == owner.get("id"):
            rule["owner"] = True
        # Resolve names for non-special subjects
        if subject and subject not in ("*", "+") and not subject.startswith("#"):
            if subject.startswith("@"):
                # Look up group name
                group_id = subject[1:]
                group = mochi.group.get(group_id)
                if group:
                    rule["name"] = group.get("name", group_id)
            elif mochi.text.valid(subject, "entity"):
                # Try directory first (for user identities), then local entities
                entry = mochi.directory.get(subject)
                if entry:
                    rule["name"] = entry.get("name", "")
                else:
                    entity = mochi.entity.info(subject)
                    if entity:
                        rule["name"] = entity.get("name", "")
        filtered_rules.append(rule)

    return {"data": {"rules": filtered_rules}}

# Action: Set access
def action_access_set(a):
    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")
    if subscribed(repo):
        return a.error.label(403, "errors.access_denied")

    if not check_admin_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    subject = a.input("subject")
    permission = a.input("permission")

    if not subject or not permission:
        return a.error.label(400, "errors.subject_and_permission_are_required")

    if permission not in ["read", "write", "none"]:
        return a.error.label(400, "errors.invalid_permission")

    # A grant names one identity, one of the owner's groups, or one of the two
    # subjects the Access tab offers as "Anyone" ("*") and "Authenticated
    # users" ("+"); setting "*" to "No access" is how a repository is made
    # private. Neither of those two takes "write": "*" matches the empty
    # identity of an anonymous caller, so it would mean anonymous push, and "+"
    # would let every signed-in person push. "#..." roles are not this action's
    # to hand out.
    if subject in ("*", "+"):
        if permission == "write":
            return a.error.label(400, "errors.invalid_subject")
    elif subject.startswith("@"):
        # A group's id is a mochi.uid(), not an entity id, and it has to be one
        # of the owner's groups: core matches a caller against those.
        group = subject[1:]
        if not mochi.text.valid(group, "id") or not mochi.group.get(group):
            return a.error.label(400, "errors.invalid_subject")
    elif not mochi.text.valid(subject, "entity"):
        return a.error.label(400, "errors.invalid_subject")

    resource = "repository/" + repo["id"]
    granter = a.user.identity.id if a.user and a.user.identity else ""

    if permission == "none" and subject.startswith("@") and hasattr(mochi.access, "replace"):
        # A group's "No access" is its "*" deny, which core takes as a veto
        # over every group's grant on the repository; in one write, so a
        # failure part way cannot leave the group with some of its rules or
        # none.
        mochi.access.replace(subject, resource, {"*": False}, granter)
    else:
        # Revoke all existing rules for this subject first
        for op in ["read", "write", "*"]:
            mochi.access.revoke(subject, resource, op)

        # Set the new permission
        if permission != "none":
            mochi.access.allow(subject, resource, permission, granter)
        elif subject != "+" or not allowed(None, repo["id"], "read"):
            # Deny all access. Not "+" while anyone may read: its rules go
            # instead (access_widen).
            mochi.access.deny(subject, resource, "*", granter)

    # Anyone may now read, so a "+" given no access before goes.
    if subject == "*" and permission == "read":
        access_widen(repo["id"])

    return {"data": {"success": True}}

# Action: Revoke access
def action_access_revoke(a):
    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")
    if subscribed(repo):
        return a.error.label(403, "errors.access_denied")

    if not check_admin_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    subject = a.input("subject")

    if not subject:
        return a.error.label(400, "errors.user_or_group_required")

    resource = "repository/" + repo["id"]

    # Remove all rules for this subject
    for op in ["read", "write", "*"]:
        mochi.access.revoke(subject, resource, op)

    return {"data": {"success": True}}

# Action: List refs (branches and tags)
def action_refs(a):
    repo = get_repo(a)
    if not repo:
        return proxy_read(a, "refs")

    if not check_read_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    # Check if remote repository
    is_remote = repo.get("owner", 1) == 0
    server = repo.get("server", "")

    if is_remote:
        # Fetch from remote server (peer=None uses directory lookup)
        peer = mochi.remote.peer(server) if server else None
        response = part_gather(repo["id"], "refs", {"repository": repo["id"]}, peer, "refs")
        if not response.get("error"):
            return {"data": response}
        return remote_error(a, response)

    # Local repository
    refs = mochi.git.refs(repo["id"])
    return {"data": {"refs": refs or []}}

# Action: List branches
def action_branches(a):
    repo = get_repo(a)
    if not repo:
        return proxy_read(a, "branches")

    if not check_read_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    # Check if remote repository
    is_remote = repo.get("owner", 1) == 0
    server = repo.get("server", "")

    if is_remote:
        # Fetch from remote server (peer=None uses directory lookup)
        peer = mochi.remote.peer(server) if server else None
        response = part_gather(repo["id"], "branches", {"repository": repo["id"]}, peer, "branches")
        if not response.get("error"):
            return {"data": response}
        return remote_error(a, response)

    # Local repository
    branches = mochi.git.branches(repo["id"])
    default = mochi.git.branch.default.get(repo["id"])

    return {"data": {
        "branches": branches or [],
        "default": default,
    }}

# Action: Create branch
def action_branch_create(a):
    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")
    if subscribed(repo):
        return a.error.label(403, "errors.access_denied")
    if not check_write_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    name = a.input("name", "").strip()
    source = a.input("source") or "HEAD"

    if not name:
        return a.error.label(400, "errors.branch_name_is_required")
    if len(name) > 256:
        return a.error.label(400, "errors.branch_name_is_too_long")
    # Without this core rejects the name inside git_branch_reference and the
    # sl_error aborts the call, answering 500 where every other ref-taking
    # action answers 400.
    if not valid_ref(name) or not valid_ref(source):
        return a.error.label(400, "errors.invalid_ref")
    # Core refuses a branch the caller may not write by raising, which would
    # answer 500; ask first so the refusal is a 403 with its reason.
    if not mochi.git.branch.writable(repo["id"], name):
        return a.error.label(403, "errors.branch_protected")

    result = mochi.git.branch.create(repo["id"], name, source)
    if not result:
        return a.error.label(400, "errors.failed_to_create_branch")

    return {"data": {"success": True, "name": name}}

# Action: Delete branch
def action_branch_delete(a):
    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")
    if subscribed(repo):
        return a.error.label(403, "errors.access_denied")
    if not check_write_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    name = a.input("name")
    if not name:
        return a.error.label(400, "errors.branch_name_is_required")
    if not valid_ref(name):
        return a.error.label(400, "errors.invalid_ref")

    default = mochi.git.branch.default.get(repo["id"])
    if name == default:
        return a.error.label(400, "errors.cannot_delete_the_default_branch")
    if not mochi.git.branch.writable(repo["id"], name):
        return a.error.label(403, "errors.branch_protected")

    result = mochi.git.branch.delete(repo["id"], name)
    if not result:
        return a.error.label(400, "errors.failed_to_delete_branch")

    return {"data": {"success": True}}

# Action: List tags
def action_tags(a):
    repo = get_repo(a)
    if not repo:
        return proxy_read(a, "tags")

    if not check_read_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    # Check if remote repository
    is_remote = repo.get("owner", 1) == 0
    server = repo.get("server", "")

    if is_remote:
        # Fetch from remote server (peer=None uses directory lookup)
        peer = mochi.remote.peer(server) if server else None
        response = part_gather(repo["id"], "tags", {"repository": repo["id"]}, peer, "tags")
        if not response.get("error"):
            return {"data": response}
        return remote_error(a, response)

    # Local repository
    tags = mochi.git.tags(repo["id"])
    return {"data": {"tags": tags or []}}

# The deepest offset core lists commits from. A page past it answers no
# commits, so a list of a longer history ends there rather than failing.
COMMITS_OFFSET_MAXIMUM = 10000

# Action: List commits
# No ref is the default branch the repository's info names, so a page can ask
# for its commits before the info has arrived. The owner answers a subscriber
# or a browser asking with no ref the same way, from event_commits.
def action_commits(a):
    repo = get_repo(a)
    if not repo:
        return proxy_read(a, "commits", {"ref": a.input("ref", ""),
                                          "limit": a.input("limit", "50"),
                                          "offset": a.input("offset", "0")})

    if not check_read_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    ref = a.input("ref", "")
    if ref and not valid_ref(ref):
        return a.error.label(400, "errors.invalid_ref")
    limit_str = a.input("limit", "50")
    offset_str = a.input("offset", "0")
    # isdigit() is not a safe guard for int(): it accepts Unicode digit
    # forms (Arabic-Indic, Devanagari) that int() then rejects, aborting the
    # action as a 500. The range checks below clamp the sign this admits.
    if not mochi.text.valid(limit_str, "integer") or not mochi.text.valid(offset_str, "integer"):
        return a.error.label(400, "errors.invalid_pagination_parameters")
    limit = int(limit_str)
    offset = int(offset_str)
    if limit < 1 or limit > 1000:
        limit = 50
    if offset < 0:
        offset = 0
    if offset > COMMITS_OFFSET_MAXIMUM:
        return {"data": {"commits": []}}

    # Check if remote repository
    is_remote = repo.get("owner", 1) == 0
    server = repo.get("server", "")

    if is_remote:
        # Fetch from remote server (peer=None uses directory lookup)
        peer = mochi.remote.peer(server) if server else None
        response = mochi.remote.request(repo["id"], "repositories", "commits", {
            "repository": repo["id"],
            "ref": ref,
            "limit": str(limit),
            "offset": str(offset)
        }, peer)
        if not response.get("error"):
            return {"data": response}
        return remote_error(a, response)

    # Local repository
    if not ref:
        ref = repo_branch_default(repo)
    commits = mochi.git.commit.list(repo["id"], ref, limit, offset)
    if commits == None:
        # A repository with no refs at all is empty, which is a normal state
        # (a freshly created repo before its first push), not an error. A ref
        # that fails to resolve in a repo WITH refs stays a 404.
        branches = mochi.git.branches(repo["id"])
        tags = mochi.git.tags(repo["id"])
        if (not branches or len(branches) == 0) and (not tags or len(tags) == 0):
            return {"data": {"commits": []}}
        return a.error.label(404, "errors.ref_not_found", ref=ref)
    return {"data": {"commits": commits or []}}

# Action: Get commit details
def action_commit(a):
    repo = get_repo(a)
    if not repo:
        return proxy_read(a, "commit", {"sha": a.input("sha", "")})

    if not check_read_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    sha = a.input("sha")
    if not sha:
        return a.error.label(400, "errors.commit_sha_is_required")

    if not valid_sha(sha):
        return a.error.label(400, "errors.invalid_commit_sha")

    # Check if remote repository
    is_remote = repo.get("owner", 1) == 0
    server = repo.get("server", "")

    if is_remote:
        peer = mochi.remote.peer(server) if server else None
        response = mochi.remote.request(repo["id"], "repositories", "commit", {
            "repository": repo["id"],
            "sha": sha
        }, peer)
        if not response.get("error"):
            return {"data": response}
        return remote_error(a, response, 404)

    commit = mochi.git.commit.get(repo["id"], sha)
    if not commit:
        return a.error.label(404, "errors.commit_not_found")

    return {"data": {"commit": commit}}

# The commit a ref names, with its sha and parents, or None when it names
# none. Core's diff and merge-base calls abort the action on a ref they cannot
# resolve, so a ref is checked here first and those calls are handed commit
# hashes.
def commit_at(repo_id, ref):
    commits = mochi.git.commit.list(repo_id, ref, 1, 0)
    if not commits:
        return None
    return commits[0]

# The sha of the commit a ref names, or None when it names none.
def commit_sha(repo_id, ref):
    commit = commit_at(repo_id, ref)
    return commit["sha"] if commit else None

diff_modes = ("direct", "diverged")

# Longest file or folder a diff may be limited to.
path_maximum = 4096

# A diff request's inputs checked, as (parameters, error label) with one of the
# two set. An empty base asks for head's own changes: from its first parent, or
# from nothing for a repository's first commit. A page showing a commit can ask
# without first reading the commit. commits asks for the commits head adds over
# base too, which only the compare page shows.
def diff_parameters(base, head, mode, path, commits):
    if base and not valid_ref(base):
        return (None, "errors.invalid_ref")
    if not head or not valid_ref(head):
        return (None, "errors.invalid_ref")
    if mode not in diff_modes or len(path) > path_maximum:
        return (None, "errors.invalid_data")
    return ({"base": base, "head": head, "mode": mode, "path": path, "commits": "true" if commits == "true" else ""}, None)

# Two commits compared: the diff and, when asked, the commits between them. "diverged" compares from where the two histories split,
# so only what head adds shows, as a merge would bring it; "direct" compares the
# two as they stand. Returns (answer, None) or (None, (status, label, ref)).
def diff_answer(repo_id, parameters):
    commit = commit_at(repo_id, parameters["head"])
    if not commit:
        return (None, (404, "errors.ref_or_commit_not_found", parameters["head"]))
    head = commit["sha"]
    base = None
    if parameters["base"]:
        base = commit_sha(repo_id, parameters["base"])
        if not base:
            return (None, (404, "errors.ref_or_commit_not_found", parameters["base"]))
    elif commit.get("parents"):
        base = commit["parents"][0]
    start = base
    if base and parameters["mode"] == "diverged":
        start = mochi.git.merge.base(repo_id, base, head)
        if not start:
            return (None, (409, "errors.no_common_history", ""))
    path = parameters["path"] or None
    commits, partial = [], False
    if start and parameters["commits"]:
        commits, partial = commit_range(repo_id, start, head)
    answer = {
        "base": base or "",
        "head": head,
        "start": start or "",
        "diff": mochi.git.diff(repo_id, start, head, path),
        "commits": commits,
    }
    # Where the core can say the list was cut short; a client finding no
    # partial judges by the list's length.
    if partial != None:
        answer["partial"] = partial
    return (answer, None)

# commit_range(repo_id, base, head) -> (list, bool or None): The commits head
# reaches and base does not, oldest first, and whether the list holds only the
# newest of them; None for that where the core cannot say.
def commit_range(repo_id, base, head):
    if hasattr(mochi.git.commit, "range"):
        listed = mochi.git.commit.range(repo_id, base, head)
        if not listed:
            return ([], False)
        return (listed["commits"], listed["partial"])
    return (mochi.git.commit.between(repo_id, base, head) or [], None)

# commit_history(repo_id, ref, path, limit) -> (list or None, bool or None):
# The commits of ref affecting path, newest first, and whether the walk
# stopped before searching all of the history; None for that where the core
# cannot say. The list is None for a ref not found.
def commit_history(repo_id, ref, path, limit):
    if hasattr(mochi.git.commit, "history"):
        listed = mochi.git.commit.history(repo_id, ref, path, limit)
        if listed == None:
            return (None, None)
        return (listed["commits"], listed["partial"])
    return (mochi.git.commit.log(repo_id, ref, path, limit), None)

# history_answer(ref, path, commits, partial) -> dict: A file history's answer,
# saying it was cut short where the core can say so.
def history_answer(ref, path, commits, partial):
    answer = {"ref": ref, "path": path, "commits": commits}
    if partial != None:
        answer["partial"] = partial
    return answer

# Action: Compare two commits, branches or tags
def action_diff(a):
    parameters, problem = diff_parameters(a.input("base", ""), a.input("head", ""), a.input("mode", "direct"), a.input("path", ""), a.input("commits", ""))
    repo = get_repo(a)
    if not repo:
        if problem:
            return a.error.label(400, problem)
        return proxy_read(a, "diff", parameters)

    if not check_read_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")
    if problem:
        return a.error.label(400, problem)

    if repo.get("owner", 1) == 0:
        server = repo.get("server", "")
        peer = mochi.remote.peer(server) if server else None
        body = {"repository": repo["id"]}
        for key in parameters:
            body[key] = parameters[key]
        response = mochi.remote.request(repo["id"], "repositories", "diff", body, peer)
        if not response.get("error"):
            return {"data": response}
        return remote_error(a, response, 404)

    answer, failure = diff_answer(repo["id"], parameters)
    if failure:
        status, key, ref = failure
        if ref:
            return a.error.label(status, key, ref=ref)
        return a.error.label(status, key)
    return {"data": answer}

# Most commits one history request lists. Core caps a listing at 1,000.
history_maximum = 1000

# Action: Commits that changed one file or folder, newest first
def action_history(a):
    combined = a.input("historypath", "")
    limit_str = a.input("limit", "100")
    if not mochi.text.valid(limit_str, "integer"):
        return a.error.label(400, "errors.invalid_pagination_parameters")
    limit = int(limit_str)
    if limit < 1 or limit > history_maximum:
        limit = 100

    repo = get_repo(a)
    if not repo:
        parts = combined.split("/", 1) if combined else []
        return proxy_read(a, "history", {
            "ref": parts[0] if parts else "",
            "path": parts[1] if len(parts) > 1 else "",
            "limit": str(limit),
        })

    if not check_read_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    if repo.get("owner", 1) == 0:
        # The owner recombines a slash-containing branch, as for blobs.
        parts = combined.split("/", 1) if combined else []
        server = repo.get("server", "")
        peer = mochi.remote.peer(server) if server else None
        response = mochi.remote.request(repo["id"], "repositories", "history", {
            "repository": repo["id"],
            "ref": parts[0] if parts else "",
            "path": parts[1] if len(parts) > 1 else "",
            "limit": str(limit),
        }, peer)
        if not response.get("error"):
            return {"data": response}
        return remote_error(a, response, 404)

    ref, path = resolve_ref(repo["id"], combined)
    if not valid_ref(ref):
        return a.error.label(400, "errors.invalid_ref")
    if not path:
        return a.error.label(400, "errors.path_is_required")
    commits, partial = commit_history(repo["id"], ref, path, limit)
    if commits == None:
        return a.error.label(404, "errors.ref_not_found", ref=ref)
    return {"data": history_answer(ref, path, commits, partial)}

# The one or two column choice for diffs, a preference of the person rather
# than of a repository: projects and wikis read and write the same one.
diff_styles = ("unified", "split")

def action_diff_preference_get(a):
    style = a.user.preference.get("diff_view") if a.user else None
    return {"data": {"style": style if style in diff_styles else "unified"}}

def action_diff_preference_set(a):
    if not a.user:
        return a.error.label(401, "errors.not_logged_in")
    style = a.input("style", "")
    if style not in diff_styles:
        return a.error.label(400, "errors.invalid_style")
    a.user.preference.set("diff_view", style)
    return {"data": {"style": style}}

# Action: Browse tree
def action_tree(a):
    repo = get_repo(a)
    if not repo:
        combined = a.input("treepath", "")
        parts = combined.split("/", 1) if combined else []
        return proxy_read(a, "tree", {
            "ref": (parts[0] if parts and parts[0] else a.input("ref", "")),
            "path": (parts[1] if len(parts) > 1 else a.input("path", "")),
        })

    if not check_read_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    is_remote = repo.get("owner", 1) == 0
    server = repo.get("server", "")

    # Parse ref and path: catch-all "treepath" contains both, resolve which part is the ref
    treepath = a.input("treepath", "")
    if treepath:
        if is_remote:
            parts = treepath.split("/", 1)
            ref = parts[0] if parts[0] else "HEAD"
            path = parts[1] if len(parts) > 1 else ""
        else:
            ref, path = resolve_ref(repo["id"], treepath)
    else:
        # No ref is the default branch the repository's info names, so the
        # files page can ask for it before the info has arrived. A subscribed
        # copy leaves the choice to the owner, whose event_tree reads it the
        # same way.
        ref = a.input("ref", "")
        path = a.input("path", "")
        if not ref and not is_remote:
            ref = repo_branch_default(repo)

    if ref and not valid_ref(ref):
        return a.error.label(400, "errors.invalid_ref")

    if is_remote:
        # Fetch from remote server
        peer = mochi.remote.peer(server) if server else None
        response = mochi.remote.request(repo["id"], "repositories", "tree", {
            "repository": repo["id"],
            "ref": ref,
            "path": path
        }, peer)
        if not response.get("error"):
            return {"data": response}
        return remote_error(a, response)

    # Local repository
    tree = mochi.git.tree(repo["id"], ref, path)
    if tree == None:
        # Check if ref exists by trying to get tree at root
        if path:
            root_tree = mochi.git.tree(repo["id"], ref, "")
            if root_tree == None:
                return a.error.label(404, "errors.ref_not_found", ref=ref)
            return a.error.label(404, "errors.path_not_found", path=path)
        if repository_empty(repo["id"]):
            # Empty repository is normal, return success with empty entries
            return {"data": {
                "ref": ref,
                "path": path,
                "entries": [],
            }}
        return a.error.label(404, "errors.ref_not_found", ref=ref)

    return {"data": {
        "ref": ref,
        "path": path,
        "entries": tree or [],
    }}

# Action: Get blob content
def action_blob(a):
    repo = get_repo(a)
    if not repo:
        combined = a.input("blobpath", "")
        parts = combined.split("/", 1) if combined else []
        return proxy_read(a, "blob", {
            "ref": (parts[0] if parts and parts[0] else a.input("ref", "HEAD")),
            "path": (parts[1] if len(parts) > 1 else a.input("path", "")),
        })

    if not check_read_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")

    is_remote = repo.get("owner", 1) == 0
    server = repo.get("server", "")

    # Parse ref and path: catch-all "blobpath" contains both
    blobpath = a.input("blobpath", "")
    if blobpath:
        if is_remote:
            parts = blobpath.split("/", 1)
            ref = parts[0] if parts[0] else "HEAD"
            path = parts[1] if len(parts) > 1 else ""
        else:
            ref, path = resolve_ref(repo["id"], blobpath)
    else:
        ref = a.input("ref", "HEAD")
        path = a.input("path", "")

    if not valid_ref(ref):
        return a.error.label(400, "errors.invalid_ref")

    if not path:
        return a.error.label(400, "errors.path_is_required")

    if is_remote:
        # Fetch from remote server
        peer = mochi.remote.peer(server) if server else None
        response = mochi.remote.request(repo["id"], "repositories", "blob", {
            "repository": repo["id"],
            "ref": ref,
            "path": path
        }, peer)
        if not response.get("error"):
            return {"data": response}
        # Fall through to error if remote unavailable
        return a.error.label(404, "errors.file_not_found", path=path)

    # Local repository
    blob = mochi.git.blob.get(repo["id"], ref, path)
    if not blob:
        # Check if ref exists
        root_tree = mochi.git.tree(repo["id"], ref, "")
        if root_tree == None:
            return a.error.label(404, "errors.ref_not_found", ref=ref)
        return a.error.label(404, "errors.file_not_found", path=path)

    # For small non-binary files, include content
    content = None
    if not blob.get("binary", False) and blob.get("size", 0) < 1024 * 1024:
        content = mochi.git.blob.content(repo["id"], ref, path)

    return {"data": {
        "ref": ref,
        "path": path,
        "sha": blob.get("sha", ""),
        "size": blob.get("size", 0),
        "binary": blob.get("binary", False),
        "content": content,
    }}

# Action: Download repository archive (zip, tar.gz, tar.bz2)
def action_archive(a):
    # Unlike the JSON reads this one streams, so the proxy goes through the same
    # relay the subscribed branch uses rather than a one-line fallback: a
    # repository this database holds no row for is answered over P2P with no
    # peer, and the owner's event_archive applies its own access check.
    repo = get_repo(a)
    if repo:
        repo_id = repo["id"]
        if not check_read_access(a, repo_id):
            return a.error.label(403, "errors.access_denied")
        is_remote = repo.get("owner", 1) == 0
        server = repo.get("server", "")
    else:
        repo_id = proxy_entity(a)
        if not repo_id:
            return a.error.label(404, "errors.repository_not_found")
        is_remote = True
        server = ""

    format = a.input("format", "")
    if format not in ["zip", "tar.gz", "tar.bz2"]:
        return a.error.label(400, "errors.format_must_be_zip_tar_gz_or_tar_bz2")

    ref = a.input("ref", "HEAD")
    if not valid_ref(ref):
        return a.error.label(400, "errors.invalid_ref")

    # This action is public, and every request builds a whole archive. Throttle
    # per repository - that is whose server does the work.
    throttle = "archive/" + repo_id
    if mochi.time.now() - mochi.broadcast.seen(throttle) < archive_age:
        return a.error.label(429, "errors.too_many_requests")
    mochi.broadcast.touch(throttle)

    content_types = {
        "zip": "application/zip",
        "tar.gz": "application/gzip",
        "tar.bz2": "application/x-bzip2",
    }

    if is_remote:
        # Proxy to the owning peer over P2P. The peer resolves the ref, picks
        # the prefix, and streams archive bytes back; we relay the bytes to
        # the browser unchanged.
        peer = mochi.remote.peer(server) if server else None
        s = mochi.remote.stream(repo_id, "repositories", "archive", {
            "ref": ref,
            "format": format,
        }, peer)
        if not s:
            return a.error.label(503, "errors.remote_connect_failed")

        # Header message: error or {filename, ...}
        head = s.read()
        if not head:
            return a.error.label(502, "errors.remote_request_failed")
        if head.get("error"):
            # The owner's own refusal - a bad ref, or its download throttle -
            # rather than a generic failure.
            return remote_error(a, head)

        filename = head.get("filename")
        if not filename:
            # Peer is running an older app version that doesn't know the
            # archive event, or returned a malformed response. Don't write a
            # zero-byte archive — surface the failure instead.
            return a.error.label(502, "errors.remote_server_does_not_support_archive_download")

        a.header("Content-Type", content_types[format])
        a.header("Content-Disposition",
                 'attachment; filename="%s"' % safe_filename(filename, "archive." + format))
        # Cap the relay: the bytes come from another peer, and without a bound a
        # hostile owner could stream without end.
        a.write.stream(s, maximum=1024 * 1024 * 1024)
        return None

    # Resolve ref to its tip commit so we can fail early on bad refs
    commits = mochi.git.commit.list(repo_id, ref, 1, 0)
    if not commits:
        return a.error.label(404, "errors.ref_or_commit_not_found", ref=ref)
    sha = commits[0]["sha"]

    # safe_filename, not the raw field: path can be "" and name admits "/" and
    # "..", and this becomes the archive's entry prefix.
    base = safe_filename(repo.get("path") or repo.get("name") or "repo", "repo")
    label = archive_label(ref, sha)
    filename = "%s-%s.%s" % (base, label, format)

    a.header("Content-Type", content_types[format])
    a.header("Content-Disposition",
             'attachment; filename="%s"' % safe_filename(filename, "archive." + format))

    mochi.git.archive(repo_id, sha, format, base)
    return None

# Open Graph meta tags. Core calls this with a params dict, not an action, runs
# it as the entity owner even for anonymous crawlers, and swallows errors.
def action_opengraph(params):
    og = {
        "title": mochi.app.label("app.name"),
        "description": mochi.app.label("opengraph.fallback.description"),
        "type": "website",
    }

    repo_id = params.get("entity", "") or params.get("repository", "")
    if not repo_id:
        return og

    row = mochi.db.row("select * from repositories where id = ?", repo_id)
    if not row:
        return og

    # mochi.access.check(None, ...) consults only the "*" grant, which exists
    # only for world-readable repositories; check_read_access needs an action.
    if not allowed(None, row["id"], "read"):
        return og

    og["title"] = row["name"]
    if row["description"]:
        og["description"] = row["description"]
    return og

# Action: Search users (for access control UI)
def action_users_search(a):
    if not a.user:
        return a.error.label(401, "errors.not_logged_in")
    query = a.input("q", "")
    results = mochi.service.call("people", "users/search", query)
    return {"data": {"results": results or []}}

# Action: List groups
def action_groups(a):
    if not a.user:
        return a.error.label(401, "errors.not_logged_in")
    results = mochi.service.call("friends", "groups/list")
    return {"data": {"groups": results or []}}

# Action: Create a new authentication token
def action_token_create(a):
    if not a.user:
        return a.error.label(401, "errors.not_logged_in")

    name = (a.input("name") or "Git access").strip()
    if len(name) > 100:
        return a.error.label(400, "errors.token_name_is_too_long_max_100_characters")
    # No entity binding - the git client stores one credential for every
    # repository the user can reach - but bound to the git route so it cannot
    # manage repositories over Bearer. Git's Basic auth is gated on the "git"
    # scope.
    token = mochi.token.create(name, ["git"], 0, ":repository/git/*path", "")
    if not token:
        return a.error.label(500, "errors.failed_to_create_token")

    return {"data": {"token": token}}

# Action: Mint the clone dialog's git credential once. A token's plaintext
# exists only at creation, so an existing one is reported as {existing: True}
# and the dialog shows the credential-less clone URL instead.
def action_token_ensure(a):
    if not a.user:
        return a.error.label(401, "errors.not_logged_in")

    name = a.input("name", "").strip()
    if not name or len(name) > 100:
        return a.error.label(400, "errors.token_name_is_too_long_max_100_characters")

    for existing in mochi.token.list() or []:
        if existing.get("name") == name:
            return {"data": {"existing": True}}

    token = mochi.token.create(name, ["git"], 0, ":repository/git/*path", "")
    if not token:
        return a.error.label(500, "errors.failed_to_create_token")

    return {"data": {"token": token}}

# Action: List authentication tokens
def action_token_list(a):
    if not a.user:
        return a.error.label(401, "errors.not_logged_in")

    tokens = mochi.token.list()
    return {"data": {"tokens": tokens or []}}

# Action: Delete authentication token
def action_token_delete(a):
    if not a.user:
        return a.error.label(401, "errors.not_logged_in")

    hash = a.input("hash", "").strip()
    if not hash or len(hash) > 128:
        return a.error.label(400, "errors.invalid_token_hash")

    ok = mochi.token.delete(hash)
    return {"data": {"ok": ok}}

# Service interface for other apps

def service_list(s, params=None):
    """List repositories owned by current user"""
    # Owned repositories only: subscribed rows (owner=0) are other people's
    # repositories, have no local git storage, and are not this user's to
    # re-share with other apps.
    return mochi.db.rows("select id, name, description, default_branch from repositories where owner = 1")

def service_branches(s, params=None):
    """List branches for a repository, flagging the default one"""
    p = params or s
    repo_id = p.get("repo", "")
    branches = mochi.git.branches(repo_id)
    if not branches:
        return branches
    # A caller has no other way to learn the default: the stored column, which
    # is all the list service publishes, is set at creation and can name a
    # branch that never existed, so only the resolved value is worth handing
    # out. Flagged per row rather than returned beside the list, which would be
    # a shape change every caller has to follow at once.
    repo = mochi.db.row("select id, default_branch, server from repositories where id=?", repo_id)
    default = repo_branch_default(repo) if repo else ""
    for b in branches:
        b["default"] = b["name"] == default
    return branches

def service_file(s, params=None):
    """Get file contents at a ref"""
    p = params or s
    repo_id = p.get("repo", "")
    ref = p.get("ref", "") or "HEAD"
    path = p.get("path", "")
    return mochi.git.blob.content(repo_id, ref, path)

def service_tree(s, params=None):
    """List directory at a ref"""
    p = params or s
    repo_id = p.get("repo", "")
    ref = p.get("ref", "") or "HEAD"
    path = p.get("path", "") or ""
    return mochi.git.tree(repo_id, ref, path)

def service_commits(s, params=None):
    """List commits between two refs"""
    p = params or s
    repo_id = p.get("repo", "")
    base = p.get("base", "")
    head = p.get("head", "")
    if base and head:
        return mochi.git.commit.between(repo_id, base, head)
    return mochi.git.commit.list(repo_id, head or "HEAD", 50, 0)

def service_diff(s, params=None):
    """Get diff between refs (for merge request display)"""
    p = params or s
    repo_id = p.get("repo", "")
    base = p.get("base", "")
    head = p.get("head", "")
    # "diverged" compares from where head left base, so a merge request shows
    # only its own changes and not, reversed, what landed on base since. A
    # caller that names no mode gets the direct comparison it always had.
    if p.get("mode", "") == "diverged":
        start = mochi.git.merge.base(repo_id, base, head)
        if start:
            base = start
    return mochi.git.diff(repo_id, base, head)

def service_can_merge(s, params=None):
    """Check if branches can be merged cleanly"""
    p = params or s
    repo_id = p.get("repo", "")
    source = p.get("source", "")
    target = p.get("target", "")
    return mochi.git.merge.check(repo_id, source, target)

# The merge author arrives as {"name", "email"}; a peer can send anything, so
# only strings are honoured and the name falls back to the platform's own.
def merge_author(author):
    if type(author) != "dict":
        author = {}
    name = author.get("name")
    email = author.get("email")
    return (name if type(name) == "string" and name else "Mochi", email if type(email) == "string" else "")

def service_merge(s, params=None):
    """Perform merge of source branch into target branch"""
    p = params or s
    repo_id = p.get("repo", "")
    source = p.get("source", "")
    target = p.get("target", "")
    message = p.get("message", "") or "Merge branch"
    author_name, author_email = merge_author(p.get("author"))
    method = p.get("method", "") or "merge"
    return mochi.git.merge.perform(repo_id, source, target, message, author_name, author_email, method)

# Helper functions

# Access levels from least to most. A grant at one level carries the levels
# before it: core settles each operation on its own, so a check asks for every
# level from the requested one up. A "*" grant answers any of them.
levels = ["read", "write"]

def allowed(subject, repo_id, level):
    return mochi.access.check.any(subject, "repository/" + repo_id, levels[levels.index(level):])

# access_widen(repo_id): while anyone may read the repository, drop "+"'s "No
# access", rules that allow nothing. "+" decides before "*", so its "*" deny
# kept every signed-in non-member out of a repository anyone signed out could
# read; without it "+" falls through to "*"'s read, as the Access tab, which
# then lists "Anyone" alone, shows.
def access_widen(repo_id):
    if not allowed(None, repo_id, "read"):
        return
    resource = "repository/" + repo_id
    rules = [rule for rule in (mochi.access.list.resource(resource) or []) if rule.get("subject") == "+"]
    if rules and not any([rule.get("grant") for rule in rules]):
        for rule in rules:
            mochi.access.revoke("+", resource, rule["operation"])

def check_read_access(a, repo_id):
    """Check if user has read access to repository"""
    # Pass None for anonymous users - "*" would be treated as a logged-in user
    user_id = a.user.identity.id if a.user and a.user.identity else None

    # For a subscribed repository (owner=0) the subscription is the grant, but
    # only for a real authenticated caller: anonymous requests run as the owner,
    # and the proxied fetches would carry the subscriber's identity.
    repo = mochi.db.row("select owner from repositories where id = ?", repo_id)
    if user_id and repo and repo.get("owner", 1) == 0:
        return True

    # For local repositories, check access control
    return allowed(user_id, repo_id, "read")

def check_write_access(a, repo_id):
    """Check if user has write access to repository"""
    if not a.user or not a.user.identity:
        return False
    return allowed(a.user.identity.id, repo_id, "write")

def check_admin_access(a, repo_id):
    """Check if user may administer the repository: its owner, and nobody else"""
    if not a.user or not a.user.identity:
        return False
    # mochi.entity.get answers the caller's own rows for the id: a list that is
    # empty for anyone but the owner, and never None.
    return len(mochi.entity.get(repo_id)) > 0

# Helper: Create P2P message headers
def headers(from_id, to_id, event):
    return {"from": from_id, "to": to_id, "service": "repositories", "event": event}

# Send a subscribe/unsubscribe to an owner whose entity may not resolve (private
# entities never list, public entries expire offline). A stored "p2p/<peer>"
# server pins the queue row to that peer so the send parks until it reconnects;
# hostname servers still route via the directory.
def registration_send(server, headers, content):
    peer = server[len("p2p/"):] if server and server.startswith("p2p/") else ""
    if peer:
        mochi.message.send.peer(peer, headers, content)
    else:
        mochi.message.send(headers, content)

# Action: Get repository recommendations
# Read the user's BCP 47 language tag, or "en" if unset / anonymous
def user_language(a):
    if not a.user:
        return "en"
    preference = a.user.preference.get("language")
    if not preference:
        return "en"
    return str(preference).strip().lower()

def action_recommendations(a):
    # Gather IDs of repositories the user already has (owned or subscribed)
    existing_ids = set()
    repos = mochi.db.rows("select id from repositories")
    if repos:
        for r in repos:
            existing_ids.add(r["id"])

    # Recommendations from the service, cached for an hour
    items = recommendation_list("repository", user_language(a))
    if items == None:
        return {"data": {"repositories": []}}

    recommendations = []

    # Get the server location from the recommendations entity so subscribers can reach the repositories
    rec_dir = mochi.directory.get(recommendation_entity)
    rec_server = ""
    if rec_dir:
        rec_server = rec_dir.get("location", "")

    for item in items:
        entity_id = item.get("entity", "")
        if entity_id and entity_id not in existing_ids:
            recommendations.append({
                "id": entity_id,
                "name": item.get("name", ""),
                "blurb": item.get("blurb", ""),
                "fingerprint": mochi.entity.fingerprint(entity_id),
                "server": rec_server,
            })
    return {"data": {"repositories": recommendations}}

# Action: Search for repositories
# Supports: name search, entity ID, fingerprint (with/without hyphens), URL
def action_search(a):
    if not a.user or not a.user.identity:
        return a.error.label(401, "errors.not_logged_in")

    search = a.input("search", "").strip()
    if not search:
        # Return empty results for empty search instead of error
        return {"data": {"results": []}}

    results = []

    # Check if search contains /repositories/ - delegate to probe
    if "/repositories/" in search:
        return action_probe(a)

    # Strip hyphens for fingerprint matching
    clean = search.replace("-", "")

    # Check if search term is an entity ID (50-51 chars base58)
    if mochi.text.valid(search, "entity"):
        entry = mochi.directory.get(search)
        if entry and entry.get("class") == "repository":
            results.append(entry)

    # Check if search term is a fingerprint (9 chars base58)
    if mochi.text.valid(clean, "fingerprint"):
        matches = mochi.directory.search("repository", "", False, fingerprint=clean)
        for entry in matches:
            found = False
            for r in results:
                if r.get("id") == entry.get("id"):
                    found = True
                    break
            if not found:
                results.append(entry)

    # Also search by name
    name_results = mochi.directory.search("repository", search, False)
    for entry in name_results:
        # Avoid duplicates
        found = False
        for r in results:
            if r.get("id") == entry.get("id"):
                found = True
                break
        if not found:
            results.append(entry)

    # The location is what subscribe stores as the server: the p2p/<peer>
    # form, so a later registration_send can pin the owner's peer.
    for result in results:
        location = result.get("location", "")
        if location.startswith("p2p/"):
            result["server"] = location

    return {"data": {"results": results}}

# Action: Probe a remote repository by URL
def action_probe(a):
    if not a.user or not a.user.identity:
        return a.error.label(401, "errors.not_logged_in")

    url = a.input("url") or a.input("search", "")
    if not url:
        return a.error.label(400, "errors.no_url_provided")

    # mochi://<peer>/<entity> - a share link pins the owner's peer directly,
    # so a non-listed repository resolves without a hostname.
    if url.startswith("mochi://"):
        rest = url[len("mochi://"):]
        if "/" not in rest:
            return a.error.label(400, "errors.invalid_url_format")
        link_peer, path = rest.split("/", 1)
        link_repo = path.split("/")[0]
        if not link_peer or not mochi.text.valid(link_repo, "entity"):
            return a.error.label(400, "errors.invalid_url_format")
        response = mochi.remote.request(link_repo, "repositories", "info", {"repository": link_repo}, link_peer)
        if response.get("error"):
            return remote_error(a, response, 404)
        return {"data": {
            "id": link_repo,
            "name": remote_field("name", response.get("name"), ""),
            "description": remote_field("description", response.get("description"), ""),
            # Derived from the entity id in the link, not taken from the peer.
            "fingerprint": mochi.entity.fingerprint(link_repo) or "",
            "class": "repository",
            "peer": link_peer,  # subscribe pins the same peer for its initial sync
            "remote": True
        }}

    # Parse URL to extract server and repository ID
    # Expected formats:
    #   https://example.com/repositories/ENTITY_ID
    #   http://example.com/repositories/ENTITY_ID
    #   example.com/repositories/ENTITY_ID
    server = ""
    repo_id = ""
    protocol = "https://"

    # Extract and preserve protocol prefix
    if url.startswith("https://"):
        protocol = "https://"
        url = url[8:]
    elif url.startswith("http://"):
        protocol = "http://"
        url = url[7:]

    # Split by /repositories/ to get server and repo ID/fingerprint
    if "/repositories/" in url:
        parts = url.split("/repositories/", 1)
        server = protocol + parts[0]
        # Repo ID is everything after /repositories/ up to next / or end
        repo_path = parts[1]
        if "/" in repo_path:
            repo_id = repo_path.split("/")[0]
        else:
            repo_id = repo_path
    else:
        return a.error.label(400, "errors.invalid_url_format_expected_https_server_repositories_repo_i")

    if not server or server == protocol:
        return a.error.label(400, "errors.invalid_url")

    # Check if it's a fingerprint (9 chars) or entity ID (50-51 chars)
    is_fingerprint = mochi.text.valid(repo_id, "fingerprint")
    is_entity_id = mochi.text.valid(repo_id, "entity")

    if not is_fingerprint and not is_entity_id:
        return a.error.label(400, "errors.invalid_repository_id_or_fingerprint_in_url")

    # If it's a fingerprint, try to resolve to entity ID via directory or server
    if is_fingerprint:
        # Try directory first
        all_repos = mochi.directory.search("repository", "", False)
        for entry in all_repos:
            if entry.get("fingerprint", "").replace("-", "") == repo_id.replace("-", ""):
                repo_id = entry.get("id")
                break

        # If still not found, we'll try the remote request with fingerprint
        # The remote server should handle fingerprint resolution

    peer = mochi.remote.peer(server) if server else None
    if not peer:
        return a.error.label(502, "errors.unable_to_connect_to_server")

    response = mochi.remote.request(repo_id, "repositories", "info", {"repository": repo_id}, peer)
    if response.get("error"):
        return a.error.label(404, "errors.repository_not_found")

    # Return repository info as a directory-like entry in results array format
    return {"data": {"results": [{
        "id": repo_id,
        "name": remote_field("name", response.get("name"), ""),
        "description": remote_field("description", response.get("description"), ""),
        # Derived from the entity id we resolved, not taken from the peer.
        "fingerprint": mochi.entity.fingerprint(repo_id) or "",
        "class": "repository",
        "server": server,
        "remote": True
    }]}}

# Action: Subscribe to a remote repository
# Produce a mochi://<server-peer>/<repository> share link for a repository
# the caller owns. The link conveys location only - a repository without the
# wildcard read grant still requires the owner to grant read (#209).
def action_share(a): # repositories_share
    if not a.user or not a.user.identity:
        return a.error.label(401, "errors.not_logged_in")
    repo_id = a.input("repository")
    if not mochi.text.valid(repo_id, "entity"):
        return a.error.label(400, "errors.invalid_repository_id")
    if not mochi.db.exists("select 1 from repositories where id = ? and owner = 1", repo_id):
        return a.error.label(403, "errors.access_denied")
    peer = mochi.server.id()
    return {"data": {"link": "mochi://" + peer + "/" + repo_id, "peer": peer, "repository": repo_id}}

def action_subscribe(a):
    if not a.user or not a.user.identity:
        return a.error.label(401, "errors.not_logged_in")
    user_id = a.user.identity.id

    repo_id = a.input("repository")
    server = a.input("server", "")
    peer = a.input("peer")  # from a mochi://<peer>/<repository> share link

    if not mochi.text.valid(repo_id, "entity"):
        return a.error.label(400, "errors.invalid_repository_id")
    # Both route the first contact and are stored: a malformed one is refused
    # here rather than after a connect attempt that fails five seconds later.
    if peer and not mochi.text.valid(peer, "peer"):
        return a.error.label(400, "errors.invalid_data")
    if server and not valid_server(server):
        return a.error.label(400, "errors.invalid_data")

    # Check if already subscribed
    existing = mochi.db.row("select * from repositories where id = ?", repo_id)
    if existing:
        return a.error.label(400, "errors.already_subscribed_to_this_repository")

    # The server column holds where the owner is reached: p2p/<peer> from a
    # share link or the directory, or the URL a pasted link named. The p2p/
    # form is what registration_send pins, so the idle resubscribe and the
    # unsubscribe reach a non-listed repository too.
    if peer and not server:
        server = "p2p/" + peer
    if not server:
        directory = mochi.directory.get(repo_id)
        if directory:
            location = directory.get("location", "")
            if location.startswith("p2p/"):
                server = location

    # Get repository info from remote or directory
    if peer or server:
        if not peer:
            peer = mochi.remote.peer(server)
        response = mochi.remote.request(repo_id, "repositories", "info", {"repository": repo_id}, peer)
        if response.get("error"):
            return a.error.label(502, "errors.remote_request_failed")
        # First contact, so there is no cached value to fall back to - a field
        # the owner sends malformed is dropped rather than stored.
        repo_name = remote_field("name", response.get("name"), "")
        repo_path = remote_field("path", response.get("path"), "")
        repo_description = remote_field("description", response.get("description"), "")
        default_branch = remote_field("default_branch", response.get("default_branch"), "main")
    else:
        # Use directory lookup when no server specified
        directory = mochi.directory.get(repo_id)
        if not directory:
            return a.error.label(404, "errors.unable_to_find_repository_in_directory_please_provide_the_re")
        repo_name = remote_field("name", directory.get("name"), "")
        repo_path = ""
        repo_description = ""
        default_branch = "main"
        # For directory-only subscriptions, server will be empty
        # This means git operations won't work, only basic metadata

    # Store locally with owner=0 (subscribed)
    now = mochi.time.now()
    fp = mochi.entity.fingerprint(repo_id) or ""
    mochi.db.execute("""
        insert into repositories (id, name, path, description, default_branch, owner, server, fingerprint, created, updated)
        values (?, ?, ?, ?, ?, 0, ?, ?, ?, ?)
    """, repo_id, repo_name, repo_path, repo_description, default_branch, server or "", fp, now, now)

    # Notify remote owner. A non-listed repository is not in the directory, so
    # when the subscription came via a share link, pin that peer.
    if peer:
        mochi.message.send.peer(peer, headers(user_id, repo_id, "subscribe"), {"name": a.user.identity.name})
    else:
        mochi.message.send(headers(user_id, repo_id, "subscribe"), {"name": a.user.identity.name})
    mochi.broadcast.touch(repo_id)

    # fp, not a fingerprint the owner supplied: this is what the client routes to.
    return {"data": {"fingerprint": fp, "name": repo_name}}

# Action: Unsubscribe from a remote repository
def action_unsubscribe(a):
    if not a.user or not a.user.identity:
        return a.error.label(401, "errors.not_logged_in")
    user_id = a.user.identity.id

    repo_id = a.input("repository")
    if not mochi.text.valid(repo_id, "entity") and not mochi.text.valid(repo_id, "fingerprint"):
        return a.error.label(400, "errors.invalid_repository_id")

    # Get repository by ID or fingerprint
    repo = mochi.db.row("select * from repositories where id = ?", repo_id)
    if not repo:
        repo = mochi.db.row("select * from repositories where fingerprint = ?", repo_id)
        if repo:
            repo_id = repo["id"]
    if not repo:
        return a.error.label(404, "errors.repository_not_found")

    if repo["owner"] == 1:
        return a.error.label(400, "errors.cannot_unsubscribe_from_owned_repository")

    # Delete local reference
    mochi.db.execute("delete from repositories where id = ?", repo_id)

    # Notify remote owner
    registration_send(repo["server"], headers(user_id, repo_id, "unsubscribe"), {})

    return {"data": {"success": True}}

# EVENT HANDLERS

# Handle info request from remote server (stream-based)
def event_info(e):
    repo_id = e.header("to")

    # Get entity info
    entity = mochi.entity.info(repo_id)
    if not entity or entity.get("class") != "repository":
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    # Get repository details from database
    repo = mochi.db.row("select * from repositories where id = ?", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    # Check read access for the requester
    requester = e.header("from")
    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    e.stream.write({
        "id": repo["id"],
        "name": repo["name"],
        "path": repo.get("path", ""),
        "description": repo["description"],
        "default_branch": repo_branch_default(repo),
        "fingerprint": mochi.entity.fingerprint(repo_id),
    })

# Handle incoming subscription
def event_subscribe(e):
    repo_id = e.header("to")
    subscriber_id = e.header("from")
    # The subscriber names ITSELF, and the row is keyed (repository, id), so
    # an unbounded value is stored verbatim per subscriber. The local paths
    # that accept a name validate it; this one took whatever arrived. "name"
    # caps at 1000 characters and excludes angle brackets and newlines.
    name = e.content("name", "")
    if type(name) != "string" or (name and not mochi.text.valid(name, "name")):
        name = ""

    # Verify repository exists and we own it
    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        return

    # Only readers may subscribe - metadata broadcasts go to every subscriber,
    # so knowing the repository's location (e.g. a share link) must not be
    # enough to receive them. Public repositories carry the wildcard read
    # grant, so this only bites when the owner turned "allow read" off (#209).
    if not allowed(subscriber_id, repo_id, "read"):
        return

    # Cap the table. An existing subscriber re-subscribing must still be
    # accepted, so only a new row is measured against the ceiling.
    if not mochi.db.exists("select 1 from subscribers where repository=? and id=?", repo_id, subscriber_id):
        held = mochi.db.row("select count(*) as subscribers from subscribers where repository=?", repo_id)
        if held and held["subscribers"] >= subscribers_maximum:
            return

    # Add to subscribers table
    now = mochi.time.now()
    mochi.db.execute("""
        replace into subscribers (repository, id, name, subscribed)
        values (?, ?, ?, ?)
    """, repo_id, subscriber_id, name, now)
    # Record them for replay now rather than waiting for the next broadcast to
    # do it, so a gap before that can still be healed.
    mochi.broadcast.subscriber.add(repo_id, subscriber_id)

# Handle unsubscription
def event_unsubscribe(e):
    repo_id = e.header("to")
    subscriber_id = e.header("from")

    # Remove from subscribers
    mochi.db.execute("delete from subscribers where repository = ? and id = ?", repo_id, subscriber_id)
    # Dropping them from the fan-out list stops new events but not replay: core
    # keeps a subscription record so a lagging subscriber can resync, and it
    # lives on the log's own clock.
    mochi.broadcast.subscriber.remove(repo_id, subscriber_id)

# Tell a repository owner to drop this subscriber: subscribe writes the local
# owner=0 row before notifying the owner, so a missing row in a broadcast
# handler is a stale roster entry. Headers invert: from=repo, to=subscriber.
# Answer an update or activity broadcast for a repository we do not hold as a
# subscription by asking the sender to stop. Nothing here proves we ever
# subscribed, and it cannot: after a local unsubscribe the row is gone, which
# is exactly the case this exists for. So the row cannot be the gate, and
# without one every bogus event a peer sends becomes an outbound message.
# Throttle per sender instead.
def unsubscribe_stale(e):
    repo_id = e.header("from")
    member_id = e.header("to")
    if not repo_id or not member_id:
        return
    # A key of its own: the bare id is the idle-resync timer for a live
    # subscription, and this path is by definition not one.
    throttle = "stale/" + repo_id
    if mochi.time.now() - mochi.broadcast.seen(throttle) <= unsubscribe_stale_age:
        return
    mochi.broadcast.touch(throttle)
    mochi.message.send(headers(member_id, repo_id, "unsubscribe"), {})

def event_update(e):
    repo_id = e.header("from")

    # Only update if we have this as a subscribed repository
    repo = mochi.db.row("select * from repositories where id = ? and owner = 0", repo_id)
    if not repo:
        unsubscribe_stale(e)
        return

    # Heard from the owner - refresh the idle-resync timer.
    mochi.broadcast.touch(repo_id)

    name = e.content("name")
    path = e.content("path")
    description = e.content("description")
    default_branch = e.content("default_branch")

    # Drop events strictly older than the stored updated. Equal is not a
    # conflict: the owner is the only writer and the subscribe snapshot stamps
    # the owner's updated, so a same-second edit must still apply.
    incoming = broadcast_integer(e.content("updated", 0))
    # The updated column is declared text, so coerce the stored side too -
    # int <= string is a runtime error in Starlark.
    stored = broadcast_integer(repo["updated"])
    if incoming and stored and incoming < stored:
        return

    updates = []
    params = []

    # Validate as the owner does locally; remote_field returns None for a
    # rejected value, which is skipped. "" is a cleared field and must apply -
    # the update is a full snapshot, so a truthiness test would never clear it.
    name = remote_field("name", name, None)
    if name != None:
        updates.append("name = ?")
        params.append(name)
    path = remote_field("path", path, None)
    if path != None:
        updates.append("path = ?")
        params.append(path)
    description = remote_field("description", description, None)
    if description != None:
        updates.append("description = ?")
        params.append(description)
    default_branch = remote_field("default_branch", default_branch, None)
    if default_branch != None:
        updates.append("default_branch = ?")
        params.append(default_branch)

    if updates:
        updates.append("updated = ?")
        params.append(incoming if incoming else mochi.time.now())
        params.append(repo_id)
        mochi.db.execute("update repositories set " + ", ".join(updates) + " where id = ?", *params)
        notify_websocket(repo_id)

# Handle activity notification from remote (push, branch, tag)
def event_activity(e):
    repo_id = e.header("from")

    # Only update if we have this as a subscribed repository
    repo = mochi.db.row("select * from repositories where id = ? and owner = 0", repo_id)
    if not repo:
        unsubscribe_stale(e)
        return

    # Heard from the owner - refresh the idle-resync timer.
    mochi.broadcast.touch(repo_id)

    # Update timestamp
    mochi.db.execute("update repositories set updated = ? where id = ?", mochi.time.now(), repo_id)

    # New push/branch/tag activity on the owner — the commit, branch, tag and
    # tree views are fetched on demand, so refresh them by invalidating the
    # subscriber's open UI.
    notify_websocket(repo_id)

# Handle notification that a repository has been deleted by its owner
def event_deleted(e):
    repo_id = e.header("from")

    # Delete local subscription
    mochi.db.execute("delete from repositories where id = ? and owner = 0", repo_id)
    notify_websocket(repo_id)

# Handle P2P request for repository refs
def event_refs(e):
    repo_id = e.header("to")
    requester = e.header("from")

    # Verify repository exists and we own it
    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    # Check read access
    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    # Get refs, the whole list or one part of it
    refs = mochi.git.refs(repo_id) or []
    part = e.content("part")
    if part != None:
        if not part_cursor(part, "refs"):
            e.stream.write({"error": "errors.invalid_data", "code": 400})
            return
        refs, next = part_slice(refs, "refs", part)
        reply = {"refs": refs, "part": part}
        if next:
            reply["next"] = next
        e.stream.write(reply)
        return
    e.stream.write({"refs": refs})

# Handle P2P request for repository branches
def event_branches(e):
    repo_id = e.header("to")
    requester = e.header("from")

    # Verify repository exists and we own it
    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    # Check read access
    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    # Get branches, the whole list or one part of it
    branches = mochi.git.branches(repo_id) or []
    default = mochi.git.branch.default.get(repo_id)
    part = e.content("part")
    if part != None:
        if not part_cursor(part, "branches"):
            e.stream.write({"error": "errors.invalid_data", "code": 400})
            return
        branches, next = part_slice(branches, "branches", part)
        reply = {"branches": branches, "default": default, "part": part}
        if next:
            reply["next"] = next
        e.stream.write(reply)
        return
    e.stream.write({"branches": branches, "default": default})

# Handle P2P request for repository tags
def event_tags(e):
    repo_id = e.header("to")
    requester = e.header("from")

    # Verify repository exists and we own it
    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    # Check read access
    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    # Get tags, the whole list or one part of it. A part reads only its own
    # tags, from the cursor on and one past a part's rows, so part_slice can
    # tell whether another follows: each tag read opens its annotation, and a
    # part reading them all made gathering the list cost the square of it.
    part = e.content("part")
    if part != None:
        if not part_cursor(part, "tags"):
            e.stream.write({"error": "errors.invalid_data", "code": 400})
            return
        after = part["after"][0] if part["after"] else ""
        tags = mochi.git.tags(repo_id, after=after, limit=PART_ROWS + 1) or []
        tags, next = part_slice(tags, "tags", part)
        reply = {"tags": tags, "part": part}
        if next:
            reply["next"] = next
        e.stream.write(reply)
        return
    e.stream.write({"tags": mochi.git.tags(repo_id) or []})

# Handle P2P request for repository commits
def event_commits(e):
    repo_id = e.header("to")
    requester = e.header("from")

    # Verify repository exists and we own it
    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    # Check read access
    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    # Get parameters
    ref = event_text(e, "ref")
    if not ref:
        ref = repo_branch_default(repo)
    if not valid_ref(ref):
        e.stream.write({"error": "errors.invalid_ref", "code": 400})
        return

    # Pagination, forwarded by the subscriber as strings; same validation and
    # cap as action_commits. Older subscribers send neither - default 50/0.
    limit = 50
    offset = 0
    limit_str = str(e.content("limit", ""))
    offset_str = str(e.content("offset", ""))
    # isdigit() is not a safe guard for int(): it accepts Unicode digit forms
    # that int() then rejects, and here the string comes from a peer, so that
    # would let one abort this handler at will.
    if mochi.text.valid(limit_str, "integer"):
        limit = int(limit_str)
        if limit < 1 or limit > 1000:
            limit = 50
    if mochi.text.valid(offset_str, "integer"):
        offset = int(offset_str)
        # The lower bound matters now the check admits a leading sign.
        if offset < 0:
            offset = 0
    if offset > COMMITS_OFFSET_MAXIMUM:
        e.stream.write({"ref": ref, "commits": []})
        return

    # Get commits
    commits = mochi.git.commit.list(repo_id, ref, limit, offset)
    e.stream.write({"ref": ref, "commits": commits or []})

# Handle P2P request for repository tree
def event_tree(e):
    repo_id = e.header("to")
    requester = e.header("from")

    # Verify repository exists and we own it
    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    # Check read access
    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    # Get parameters
    ref = event_text(e, "ref")
    if not ref:
        ref = repo_branch_default(repo)
    path = event_text(e, "path")

    # The subscriber splits the URL on the first slash, so a slash-containing
    # branch arrives as ref "feature", path "login/src": recombine and resolve
    # against the real refs. Git forbids a ref and a ref directory sharing a
    # name. Only the ref half is held to the ref syntax: a file path may carry
    # spaces and other characters a ref cannot.
    combined = ref + "/" + path if path else ref
    ref, path = resolve_ref(repo_id, combined)
    if not valid_ref(ref):
        e.stream.write({"error": "errors.invalid_ref", "code": 400})
        return

    entries = mochi.git.tree(repo_id, ref, path)
    if entries == None:
        # An empty repository has nothing to list; anything else is a ref or
        # path that does not exist, and the subscriber shows that rather than
        # an empty listing.
        if repository_empty(repo_id):
            e.stream.write({"ref": ref, "path": path, "entries": []})
            return
        e.stream.write({"error": "errors.ref_not_found_remote", "code": 404})
        return
    e.stream.write({"ref": ref, "path": path, "entries": entries})

# Handle P2P request for repository blob
def event_blob(e):
    repo_id = e.header("to")
    requester = e.header("from")

    # Verify repository exists and we own it
    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    # Check read access
    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    # Get parameters
    ref = event_text(e, "ref")
    if not ref:
        ref = repo_branch_default(repo)
    path = event_text(e, "path")

    # Same slash-containing-ref recombination as event_tree above.
    combined = ref + "/" + path if path else ref
    ref, path = resolve_ref(repo_id, combined)
    if not valid_ref(ref):
        e.stream.write({"error": "errors.invalid_ref", "code": 400})
        return

    # Get blob metadata
    blob = mochi.git.blob.get(repo_id, ref, path)
    if not blob:
        e.stream.write({"error": "errors.file_not_found", "code": 404})
        return

    # For small non-binary files, include content
    content = None
    if not blob.get("binary", False) and blob.get("size", 0) < 1024 * 1024:
        content = mochi.git.blob.content(repo_id, ref, path)

    e.stream.write({
        "ref": ref,
        "path": path,
        "sha": blob.get("sha", ""),
        "size": blob.get("size", 0),
        "binary": blob.get("binary", False),
        "content": content,
    })

# Handle P2P request for a single commit
def event_commit(e):
    repo_id = e.header("to")
    requester = e.header("from")

    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    sha = event_text(e, "sha")
    if not sha:
        e.stream.write({"error": "errors.commit_sha_is_required", "code": 400})
        return
    # action_commit requires this of an HTTP caller; a peer was trusted to send
    # a real one, and plumbing.NewHash silently hashes whatever arrives.
    if not valid_sha(sha):
        e.stream.write({"error": "errors.invalid_commit_sha", "code": 400})
        return

    commit = mochi.git.commit.get(repo_id, sha)
    if not commit:
        e.stream.write({"error": "errors.commit_not_found", "code": 404})
        return

    e.stream.write({"commit": commit})

# Handle P2P request comparing two commits, branches or tags
def event_diff(e):
    repo_id = e.header("to")
    requester = e.header("from")

    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    parameters, problem = diff_parameters(event_text(e, "base"), event_text(e, "head"), event_text(e, "mode", "direct"), event_text(e, "path"), event_text(e, "commits"))
    if problem:
        e.stream.write({"error": problem, "code": 400})
        return

    answer, failure = diff_answer(repo_id, parameters)
    if failure:
        status, key, ref = failure
        # The subscriber localises a bare key; this one names no ref.
        if ref:
            key = "errors.ref_not_found_remote"
        e.stream.write({"error": key, "code": status})
        return
    e.stream.write(answer)

# Handle P2P request for the commits that changed one file or folder
def event_history(e):
    repo_id = e.header("to")
    requester = e.header("from")

    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    ref = event_text(e, "ref")
    if not ref:
        ref = repo_branch_default(repo)
    path = event_text(e, "path")
    # Same slash-containing-ref recombination as event_tree.
    combined = ref + "/" + path if path else ref
    ref, path = resolve_ref(repo_id, combined)
    if not valid_ref(ref):
        e.stream.write({"error": "errors.invalid_ref", "code": 400})
        return
    if not path:
        e.stream.write({"error": "errors.path_is_required", "code": 400})
        return

    limit = 100
    limit_str = event_text(e, "limit")
    if mochi.text.valid(limit_str, "integer"):
        limit = int(limit_str)
        if limit < 1 or limit > history_maximum:
            limit = 100

    commits, partial = commit_history(repo_id, ref, path, limit)
    if commits == None:
        e.stream.write({"error": "errors.ref_not_found_remote", "code": 404})
        return
    e.stream.write(history_answer(ref, path, commits, partial))

# Handle P2P request for repository archive
def event_archive(e):
    repo_id = e.header("to")
    requester = e.header("from")

    repo = mochi.db.row("select * from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    if not allowed(requester, repo_id, "read"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    format = e.content("format", "")
    if format not in ["zip", "tar.gz", "tar.bz2"]:
        e.stream.write({"error": "errors.format_must_be_zip_tar_gz_or_tar_bz2", "code": 400})
        return

    ref = event_text(e, "ref") or "HEAD"
    if not valid_ref(ref):
        e.stream.write({"error": "errors.invalid_ref", "code": 400})
        return

    # The gate action_archive applies to a local download: a subscriber's
    # request builds the archive here, so it is metered here too.
    throttle = "archive/" + repo_id
    if mochi.time.now() - mochi.broadcast.seen(throttle) < archive_age:
        e.stream.write({"error": "errors.too_many_requests", "code": 429})
        return
    mochi.broadcast.touch(throttle)

    commits = mochi.git.commit.list(repo_id, ref, 1, 0)
    if not commits:
        # A key, not prose: the subscriber resolves it in its own language. The
        # ref cannot ride along - the stream carries no arguments - so this uses
        # the unparameterised key rather than one whose {ref} would render empty.
        e.stream.write({"error": "errors.ref_not_found_remote", "code": 404})
        return
    sha = commits[0]["sha"]

    # safe_filename, not the raw field: path is strictly validated but falls
    # back to "" for a subscribed or directory-only repository, so base drops
    # through to name - and name is only checked against mochi.text.valid
    # "name", which is ^[^<>\r\n]{1,1000}$ and admits "/" and "..". This value
    # becomes the archive's entry prefix, so a peer could shape the paths
    # inside an archive their subscribers download.
    base = safe_filename(repo.get("path") or repo.get("name") or "repo", "repo")
    label = archive_label(ref, sha)
    filename = "%s-%s.%s" % (base, label, format)

    # Header response, then raw archive bytes on the same stream
    e.stream.write({"filename": filename, "sha": sha, "prefix": base})
    mochi.git.archive(repo_id, sha, format, base, e.stream)

# Merge requested over P2P. Authorise the verified sender (e.header("from"))
# against repository write - this runs as the owner, so git_can_write would
# pass. Error strings are label keys resolved by the calling app.
def event_merge(e):
    repo_id = e.header("to")
    requester = e.header("from")

    # We must own the canonical repository to merge it. Report not-found as
    # access-denied so an unauthorized caller cannot probe repository existence.
    repo = mochi.db.row("select id from repositories where id = ? and owner = 1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    if not allowed(requester, repo_id, "write"):
        e.stream.write({"error": "errors.access_denied", "code": 403})
        return

    source = event_text(e, "source")
    target = event_text(e, "target")
    if not source or not target:
        e.stream.write({"error": "errors.repository_source_and_target_required", "code": 400})
        return
    if not valid_ref(source) or not valid_ref(target):
        e.stream.write({"error": "errors.invalid_ref", "code": 400})
        return

    # An event runs as the owner, so core's own check on the target branch
    # passes here: ask it for the sender instead.
    if not mochi.git.branch.writable(repo_id, target, requester if mochi.text.valid(requester, "entity") else ""):
        e.stream.write({"error": "errors.branch_protected", "code": 403})
        return

    message = event_text(e, "message") or "Merge branch"
    method = event_text(e, "method") or "merge"
    if method not in ["merge", "squash", "rebase"]:
        e.stream.write({"error": "errors.invalid_data", "code": 400})
        return
    author_name, author_email = merge_author(e.content("author"))

    result = mochi.git.merge.perform(repo_id, source, target, message, author_name, author_email, method)
    if result == None:
        e.stream.write({"error": "errors.repositories_service_unavailable", "code": 500})
        return
    e.stream.write(result)

# BROADCAST FUNCTIONS (for sending updates to subscribers)

# error_message_timeout: a fan-out to this subscriber aged out undelivered. Drop
# them only when the directory shows no host left (locations == 0), not on a
# transient outage or a migration in progress.
def error_message_timeout(e):
    if e.detail.get("locations", 1) != 0:
        return
    mochi.db.execute("delete from subscribers where id=?", e.entity)

# error_subscriber_unreachable: core suspended this subscriber - every
# delivery across the whole evict window failed with no contradicting
# success - and asks us to drop them so fan-out stops paying for a dead
# host. If they return, they re-subscribe.
def error_subscriber_unreachable(e):
    mochi.db.execute("delete from subscribers where id=?", e.entity)


# notify_websocket: tell any locally-open repository UI that a subscribed repo
# changed, so the web refreshes the moment a remote owner's metadata edit or
# push activity lands locally instead of staying stale until a manual reload.
# The key is the repo's fingerprint, matching the web's websocket connection.
def notify_websocket(repo_id):
    if not repo_id:
        return
    fp = mochi.entity.fingerprint(repo_id)
    if fp:
        mochi.websocket.write(fp, {"type": "repository/update", "repository": repo_id})

# Broadcast metadata update to all subscribers via the durable broadcast log
# (sequence + gap-detection live in core, matching feeds/forums/projects/crm).
# A subscribed repository is a private entity on the subscriber's server, so
# the core per-user directory carries the route - no app-level peer plumbing.
def broadcast_update(repo):
    subscriber_ids = [s["id"] for s in mochi.db.rows("select id from subscribers where repository = ?", repo["id"])]
    if not subscriber_ids:
        return
    mochi.broadcast.send(repo["id"], repo["id"], subscriber_ids, "repositories", "update",
        {"name": repo["name"], "path": repo.get("path", ""), "description": repo["description"], "default_branch": repo_branch_default(repo), "updated": repo.get("updated", 0)})

# Broadcast deletion notification to all subscribers via the broadcast log.
def broadcast_deleted(repo):
    subscriber_ids = [s["id"] for s in mochi.db.rows("select id from subscribers where repository = ?", repo["id"])]
    if not subscriber_ids:
        return
    mochi.broadcast.send(repo["id"], repo["id"], subscriber_ids, "repositories", "deleted", {})

# error_broadcast_gap: core calls this when an unfillable broadcast gap was
# skipped. Each "update" is a full metadata snapshot, so recovery is just a
# fresh info fetch from the owner (peer=None resolves the private repo via the
# learned user directory). Owners are the canonical source and never resync.
def error_broadcast_gap(e):
    row = mochi.db.row("select * from repositories where id=? and owner=0", e.entity)
    if not row:
        return
    server = row["server"] or ""
    peer = mochi.remote.peer(server) if server else None
    response = mochi.remote.request(e.entity, "repositories", "info", {"repository": e.entity}, peer)
    if not response or response.get("error"):
        return
    mochi.db.execute("update repositories set name=?, path=?, description=?, default_branch=?, updated=? where id=?",
        remote_field("name", response.get("name"), row["name"]),
        remote_field("path", response.get("path"), row.get("path", "")),
        remote_field("description", response.get("description"), row["description"]),
        remote_field("default_branch", response.get("default_branch"), row["default_branch"]),
        response.get("updated", mochi.time.now()), e.entity)
    mochi.broadcast.touch(e.entity)
    notify_websocket(e.entity)
