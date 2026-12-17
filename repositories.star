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

# The error keys this app's owner side answers a peer with: its event_*
# handlers and the answers a requester builds for itself (part_gather,
# remote_request). A key from anywhere else is shown as errors.remote, since
# core shows a key its catalogue lacks as the text it is, so an owner could
# otherwise put any words it liked in front of its subscribers.
REMOTE_ERRORS = [
    "errors.access_denied",
    "errors.branch_protected",
    "errors.commit_not_found",
    "errors.commit_sha_is_required",
    "errors.file_not_found",
    "errors.format_must_be_zip_tar_gz_or_tar_bz2",
    "errors.invalid_commit_sha",
    "errors.invalid_data",
    "errors.invalid_ref",
    "errors.no_common_ancestor",
    "errors.no_common_history",
    "errors.path_is_required",
    "errors.ref_not_found_remote",
    "errors.remote",
    "errors.repositories_service_unavailable",
    "errors.repository_not_found",
    "errors.repository_source_and_target_required",
    "errors.too_many_requests",
]

# path is the file the request named, which errors.file_not_found names: the
# one key an owner sends that takes an argument, and one the requester knows.
def remote_error(a, response, code=502, path=""):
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
    if type(key) != "string" or key not in REMOTE_ERRORS:
        key = "errors.remote"
    if response.get("transport"):
        mochi.log.info("Remote transport error: %s", response.get("error"))
        a.error.label(status, "errors.remote")
    elif key == "errors.file_not_found":
        a.error.label(status, key, path=path)
    else:
        # The remote sends a stable label key; localise it in the caller's language.
        a.error.label(status, key)

# The fields of an owner's answer to each event that a page or a caller reads,
# with the type each must hold. A field absent from the answer is let through:
# the owner omits what it has not got (a binary file's content).
REMOTE_SHAPES = {
    "info": {"id": "string", "name": "string", "path": "string", "description": "string", "default_branch": "string", "allow_read": "bool"},
    "commits": {"ref": "string", "commits": "list"},
    "commit": {"commit": "dict"},
    "diff": {"base": "string", "head": "string", "start": "string", "diff": "string", "commits": "list", "partial": "bool"},
    "history": {"ref": "string", "path": "string", "commits": "list", "partial": "bool"},
    "tree": {"ref": "string", "path": "string", "entries": "list", "more": "bool"},
    "blob": {"ref": "string", "path": "string", "sha": "string", "size": "int", "binary": "bool", "content": "string", "raw": "bool"},
    "merge/check": {"mergeable": "bool", "can_merge": "bool", "conflicts": "list"},
    "merge": {"success": "bool", "conflicts": "list"},
}

# remote_request(repo_id, event, body, peer=None) -> dict: The owner's answer
# to event, or an error answer where it sent something other than a dict, or a
# field a page reads (REMOTE_SHAPES) of the wrong type. mochi.remote.request
# returns whatever the far side wrote, and .get on a list or a string would
# abort the action as a server fault on this server.
def remote_request(repo_id, event, body, peer=None):
    response = mochi.remote.request(repo_id, "repositories", event, body, peer)
    if type(response) != "dict":
        return {"error": "errors.remote", "code": 502}
    if response.get("error"):
        return response
    for field, kind in REMOTE_SHAPES.get(event, {}).items():
        value = response.get(field)
        if value == None:
            continue
        actual = type(value)
        if actual == "tuple":
            actual = "list"
        elif actual == "float" and kind == "int":
            actual = "int"
        if actual != kind:
            return {"error": "errors.remote", "code": 502}
    return response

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
    if version == 5:
        # size was laid at 0 and nothing ever wrote it.
        if any([c["name"] == "size" for c in mochi.db.table("repositories")]):
            mochi.db.execute("alter table repositories drop column size")
    if version == 6:
        # The names and paths of a user's own repositories are unique, which
        # action_create's two looks could not make so: two creations at once
        # both passed them. A database already holding a name or a path twice
        # keeps its rows, which are the user's to rename, and goes without that
        # index; the log says so.
        for column in ["name", "path"]:
            held = mochi.db.rows("select " + column + " as value, count(*) as copies from repositories where owner=1 and " + column + "!='' group by " + column + " having count(*)>1") or []
            if held:
                mochi.log.info("Repositories: %d %s(s) held by more than one of this account's repositories, so they are not made unique: %s", len(held), column, ", ".join([str(row["value"]) for row in held]))
                continue
            mochi.db.execute("create unique index if not exists repositories_unique_" + column + " on repositories(" + column + ") where owner=1 and " + column + "!=''")

# Database schema
def database_create():
    mochi.db.execute("""
        create table repositories (
            id text primary key not null,
            name text not null default '',
            path text not null default '',
            description text not null default '',
            default_branch text not null default 'main',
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
    # A user's own repositories hold each name and path once; subscribed copies
    # of other people's repositories may share them.
    mochi.db.execute("create unique index repositories_unique_name on repositories(name) where owner=1 and name!=''")
    mochi.db.execute("create unique index repositories_unique_path on repositories(path) where owner=1 and path!=''")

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

# Minimum gap between archive requests for one repository by one caller.
# action_archive is public, so anyone can ask for a full archive of any ref in
# any of three formats.
archive_age = 10

# archive_throttled(repo_id, caller) -> bool: Whether an archive of the
# repository was asked for within archive_age, stamping the request when it was
# not: by caller, a signed-in caller's identity, or the clock a peer's request
# is metered on (archive_sender), never the identity it sends, which a peer
# makes at will. A signed-out caller is metered
# by core, by the network address an app is not told, and core keeps each
# archive it builds, so a repeat is a file read. Kept in the cache, whose entry
# age is meant for such bookkeeping, of the account the request works on: the
# owner's for a peer's request, the caller's own when signed in.
def archive_throttled(repo_id, caller):
    name = "throttle/archive/%s/%s" % (repo_id, caller)
    age = mochi.cache.age(name)
    if age != None and age < archive_age:
        return True
    mochi.cache.write(name, "")
    return False

# archive_sender(e) -> string: the clock a peer's archive request is metered
# on (archive_throttled): the network core classes the connection's address
# under (an IPv4 address or an IPv6 /64), which the identities and peers one
# host makes share; for a relayed connection, whose address is its relay's,
# the relay alone, shared by every server behind it, since a peer costs
# nothing to make and keyed with the sending peer as well each minted peer
# would bring a clock of its own; and one clock for every peer of the
# repository where core gives no class, for a sender on this server or a core
# from before the network header, which ships with mochi.lock. A test sets
# the development values "network" and "relayed" to stand in for both, on
# any sender.
def archive_sender(e):
    network = development("network", "")
    relayed = development("relayed", "") == "1"
    if not network and hasattr(mochi, "lock") and not e.header("local"):
        network = e.header("network") or ""
        relayed = e.header("relayed") == "1"
    if not network:
        return "peers"
    if relayed:
        return "relayed/" + network
    return "network/" + network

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
# limit is the most bytes the name keeps.
def safe_filename(name, fallback, limit=100):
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
    return name_cut(out, limit)

# name_cut(name, limit) -> name cut to at most limit bytes, never inside a
# character, keeping a short extension whole so the file still opens as what
# it is.
def name_cut(name, limit):
    if len(name) <= limit:
        return name
    extension = ""
    dot = name.rfind(".")
    if dot > 0 and len(name) - dot <= 16 and len(name) - dot < limit:
        extension = name[dot:]
        name = name[:dot]
    room = limit - len(extension)
    count = room
    for _ in range(room + 1):
        head = mochi.text.cut(name, count)
        if len(head) <= room:
            return head + extension
        # A character is at most four bytes, so dropping a quarter of the
        # excess in characters never drops more than it must.
        count -= max(1, (len(head) - room + 3) // 4)
    return extension

# disposition(name) -> the Content-Disposition of a download saved as name:
# filename an ASCII stand-in every client reads, and filename* the name itself
# (RFC 6266), where it is not ASCII.
def disposition(name):
    plain = ""
    for c in name.codepoints():
        plain += c if ord(c) < 128 else "_"
    value = 'attachment; filename="%s"' % plain
    if plain == name:
        return value
    # Starlark's % has no field width, so each byte is spelt in hex by hand.
    hexadecimal = "0123456789ABCDEF"
    encoded = ""
    for byte in name.elem_ords():
        c = chr(byte)
        if byte < 128 and (c.isalnum() or c in "!#$&+-.^_`|~"):
            encoded += c
        else:
            encoded += "%" + hexadecimal[byte // 16] + hexadecimal[byte % 16]
    return value + "; filename*=UTF-8''" + encoded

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

# The most entries one page of a directory listing holds; core lists no more
# in one call.
TREE_PAGE = 1000

# The longest entry name a page may start after: git keeps a name in a tree
# entry of its own, which no file system lets run past 4096 bytes.
TREE_AFTER = 4096

# tree_present(repo_id, ref, path) -> bool: Whether ref names a commit holding
# directory path. One entry is asked for, so a directory too large to list
# whole (core lists more than 10,000 entries only in pages) is not refused.
def tree_present(repo_id, ref, path):
    return mochi.git.tree(repo_id, ref, path, limit=1) != None

# tree_page(repo_id, ref, path, after, limit) -> dict or None: The entries of
# directory path after the one named after, at most limit of them in git's
# order, as {"entries", "more"}, and "next", the cursor the following page
# starts after, where the core names one; None for a ref or path not found.
def tree_page(repo_id, ref, path, after, limit):
    return mochi.git.tree(repo_id, ref, path, after=after, limit=limit)

# tree_answer(ref, path, tree) -> dict: A page of a listing as an action or a
# peer answers it: next only where the core named it, so a reader asks for the
# following page after the cursor rather than after the last entry's name.
def tree_answer(ref, path, tree):
    answer = {"ref": ref, "path": path, "entries": tree["entries"] or [], "more": tree["more"]}
    if tree.get("next"):
        answer["next"] = tree["next"]
    return answer

# tree_window(after, limit) -> (after, limit) or None: A listing's page as a
# client or a peer asked for it, None where either is not one. No limit is a
# whole page. after is an entry's name, or the cursor a page answered as next,
# which ends in "/" where it names a folder, as git orders one.
def tree_window(after, limit):
    if type(after) != "string" or len(after) > TREE_AFTER + 1:
        return None
    if "/" in (after[:-1] if after.endswith("/") else after):
        return None
    if limit == "" or limit == None:
        return (after, TREE_PAGE)
    limit = str(limit)
    if not mochi.text.valid(limit, "integer"):
        return None
    limit = int(limit)
    if limit < 1 or limit > TREE_PAGE:
        limit = TREE_PAGE
    return (after, limit)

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
        if tree_present(repo_id, candidate, ""):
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
        repos = mochi.db.rows("select id, name, path, description, default_branch, owner, server, created, updated from repositories")
    else:
        # Anonymous users see only local repositories with public read access.
        # access-ok: the rows are the route owner's own (owner=1), and each is kept below only if allowed(None, id, "read")
        repos = mochi.db.rows("select id, name, path, description, default_branch, owner, server, created, updated from repositories where owner=1")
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

# development(name, default) -> value: what a test sets for name on a
# development server (mochi.development.value: "parts/rows" for PART_ROWS,
# "parts/key" for PART_KEY, "parts/time" for PART_TIME, "parts/gathered" for
# PART_GATHERED), so a flow can page a small repository without rewriting this
# file; default everywhere else.
def development(name, default):
    return mochi.development.value(name, default)

# part_cursor(value, name) -> bool: whether value is a cursor into list name.
def part_cursor(value, name):
    if type(value) != "dict" or len(value) != 2 or value.get("list") != name:
        return False
    after = value.get("after")
    if type(after) not in ["list", "tuple"] or len(after) > 1:
        return False
    longest = development("parts/key", PART_KEY)
    for key in after:
        if type(key) != "string" or len(key) > longest:
            return False
    return True

# part_slice(items, name, part) -> (items, next): the part of a list from the
# cursor on, and the cursor of the part after it, or None after the last.
def part_slice(items, name, part):
    key = PART_KEYS[name]
    after = part["after"][0] if part["after"] else None
    out = []
    size = 0
    rows = development("parts/rows", PART_ROWS)
    for item in sorted(items or [], key=lambda i: i.get(key) or ""):
        if after != None and (item.get(key) or "") <= after:
            continue
        cost = 64 + len(item.get(key) or "") + len(item.get("message") or "")
        if out and (len(out) >= rows or size + cost > PART_BYTES):
            return out, {"list": name, "after": [out[-1].get(key) or ""]}
        out.append(item)
        size += cost
    return out, None

# part_items(value, name) -> bool: whether an owner's list name is one a reader
# can show: a list of dicts, each naming itself by its PART_KEYS field as text.
def part_items(value, name):
    if type(value) not in ["list", "tuple"]:
        return False
    key = PART_KEYS[name]
    for item in value:
        if type(item) != "dict" or type(item.get(key)) != "string":
            return False
    return True

# part_default(reply) -> bool: whether the default branch an owner's reply
# names, if any, is text.
def part_default(reply):
    return reply.get("default") == None or type(reply.get("default")) == "string"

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
    rows = development("parts/rows", PART_ROWS)
    budget = development("parts/time", PART_TIME)
    gathered = development("parts/gathered", PART_GATHERED)
    for _ in range(PART_PARTS):
        if first != None and mochi.time.now() - started >= budget:
            return {"error": "errors.remote", "code": 502}
        reply = mochi.remote.request(repo_id, "repositories", event, dict(content, part=part), peer)
        if type(reply) != "dict" or reply.get("error"):
            if first == None and type(reply) == "dict":
                return reply
            return {"error": "errors.remote", "code": 502}
        if reply.get("part") == None:
            # An owner from before parts answers the whole list at once, held
            # to the same shape as a part's.
            if first == None and part_items(reply.get(name), name) and part_default(reply):
                return reply
            return {"error": "errors.remote", "code": 502}
        value = reply.get(name)
        if not part_items(value, name) or len(value) > rows or (first == None and not part_default(reply)):
            return {"error": "errors.remote", "code": 502}
        held += len(str(reply))
        if held > gathered:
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
        response = remote_request(repo_id, event, body)
    if not response or response.get("error"):
        return remote_error(a, response or {"code": 404, "error": "errors.repository_not_found"}, path=body.get("path") or "")
    return {"data": response}

# info_shared(response, info) -> dict: info, with whether anyone may read the
# repository where its owner said. An owner from before it said leaves it out,
# and the clone dialog then mints a token rather than offering an address that
# may need one.
def info_shared(response, info):
    if type(response.get("allow_read")) == "bool":
        info["allow_read"] = response["allow_read"]
    return info

# The page shape for a proxied repository. Not "remote": that flag means "I hold
# a subscribed copy" and drives the Unsubscribe button, which would refuse here.
def proxy_info(a):
    repo_id = proxy_entity(a)
    if not repo_id:
        return a.error.label(404, "errors.repository_not_found")
    response = remote_request(repo_id, "info", {"repository": repo_id})
    if not response or response.get("error"):
        return remote_error(a, response or {"code": 404, "error": "errors.repository_not_found"})
    return {"data": info_shared(response, {
        "entity": True,
        "id": repo_id,
        "fingerprint": mochi.entity.fingerprint(repo_id),
        "name": remote_field("name", response.get("name"), ""),
        "path": remote_field("path", response.get("path"), ""),
        "description": remote_field("description", response.get("description"), ""),
        "default_branch": remote_field("default_branch", response.get("default_branch"), "main"),
        "created": "",
        "updated": "",
        "privacy": "public",
        "isAdmin": False,
        "owner": 0,
        "server": "",
        "remote": False,
    })}

# repository_shared(repo_id) -> bool: Whether anyone may read the repository,
# so it clones without a token: its "*" read grant.
def repository_shared(repo_id):
    for entry in mochi.access.list.resource("repository/" + repo_id) or []:
        if entry.get("subject") == "*" and entry.get("operation") == "read" and entry.get("grant") == 1:
            return True
    return False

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
        response = remote_request(repo["id"], "info", {"repository": repo["id"]}, peer)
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
                broadcast_integer(response.get("updated"), 0) or repo["updated"], repo["id"])

            return {"data": info_shared(response, {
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
                "created": repo["created"],
                "updated": repo["updated"],
                "privacy": "public",
                "isAdmin": False,
                "owner": 0,
                "server": server,
                "remote": True,
            })}

        # Fall back to cached data if remote is unavailable. Whether anyone may
        # read it is not known, so it is left out.
        return {"data": {
            "entity": True,
            "id": repo["id"],
            "fingerprint": mochi.entity.fingerprint(repo["id"]),
            "name": repo["name"],
            "path": repo.get("path", ""),
            "description": repo["description"],
            "default_branch": repo["default_branch"],
            "created": repo["created"],
            "updated": repo["updated"],
            "privacy": "public",
            "isAdmin": False,
            "owner": 0,
            "server": server,
            "remote": True,
        }}

    # Get entity privacy setting
    entity_info = mochi.entity.info(repo["id"])
    privacy = entity_info["privacy"] if entity_info else "private"

    allow_read = repository_shared(repo["id"])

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

    # Check for duplicate name and path among the user's own repositories: a
    # subscribed copy keeps its owner's, which the unique indexes leave out.
    existing = mochi.db.row("select id from repositories where name = ? and owner = 1", name)
    if existing:
        return a.error.label(400, "errors.a_repository_with_that_name_already_exists")

    existing_path = mochi.db.row("select id from repositories where path = ? and owner = 1", path)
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

    # The creator's grant straight away, so every step from here runs with it
    # in place: the cleanup below among them, whose mochi.git.delete core
    # refuses without repository write.
    creator = a.user.identity.id if a.user and a.user.identity else ""
    if creator:
        mochi.access.allow(creator, "repository/" + entity_id, "*", creator)

    # Re-check uniqueness after the slow entity/git work, so a concurrent create
    # that took the name or path meanwhile is refused before anything is
    # written; the insert below is ignored for the one that still slips past.
    if mochi.db.exists("select 1 from repositories where name = ? and owner = 1", name):
        repository_discard(entity_id, creator)
        return a.error.label(400, "errors.a_repository_with_that_name_already_exists")
    if mochi.db.exists("select 1 from repositories where path = ? and owner = 1", path):
        repository_discard(entity_id, creator)
        return a.error.label(400, "errors.repository_path_taken")

    # Create database record. The unique indexes on an owned repository's name
    # and path settle a race the looks above lose: the insert is ignored, and
    # the loser is refused as a plain duplicate is.
    now = mochi.time.now()
    fp = mochi.entity.fingerprint(entity_id) or ""
    inserted = mochi.db.execute("""
        insert or ignore into repositories (id, name, path, description, default_branch, fingerprint, created, updated)
        values (?, ?, ?, ?, 'main', ?, ?, ?)
    """, entity_id, name, path, description, fp, now, now)
    if not inserted:
        repository_discard(entity_id, creator)
        if mochi.db.exists("select 1 from repositories where owner=1 and name=?", name):
            return a.error.label(400, "errors.a_repository_with_that_name_already_exists")
        return a.error.label(400, "errors.repository_path_taken")

    # Public read access (allow anyone to read)
    if allow_read:
        mochi.access.allow("*", "repository/" + entity_id, "read", creator)

    fingerprint = mochi.entity.fingerprint(entity_id)
    return {"data": {"id": entity_id, "fingerprint": fingerprint, "name": name, "path": path, "url": "/" + fingerprint}}

# repository_discard(entity_id, creator): Remove a repository action_create
# made and then refused: its git data while the creator's grant still stands,
# then the grant, then the entity.
def repository_discard(entity_id, creator):
    mochi.git.delete(entity_id)
    if creator:
        mochi.access.revoke(creator, "repository/" + entity_id, "*")
    mochi.entity.delete(entity_id)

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
        existing = mochi.db.row("select id from repositories where path = ? and id != ? and owner = 1", path, repo["id"])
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
        # The path's unique index settles a change racing another to the same
        # path: the update is ignored, and refused as a plain duplicate is.
        if not mochi.db.execute("update or ignore repositories set " + ", ".join(updates) + " where id = ?", *params):
            return a.error.label(400, "errors.repository_path_taken")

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
    if mochi.db.exists("select 1 from repositories where name=? and id!=? and owner=1", name, repo["id"]):
        return a.error.label(400, "errors.a_repository_with_that_name_already_exists")

    # Local database first: its unique index settles a rename racing another
    # change to the same name, before the directory is told.
    if not mochi.db.execute("update or ignore repositories set name=?, updated=? where id=?", name, mochi.time.now(), repo["id"]):
        return a.error.label(400, "errors.a_repository_with_that_name_already_exists")

    # Update entity (handles directory, network publishing)
    mochi.entity.update(repo["id"], name=name)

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

    if permission == "none" and subject.startswith("@"):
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
        response = remote_request(repo["id"], "commits", {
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
        response = remote_request(repo["id"], "commit", {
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

# commit_range(repo_id, base, head) -> (list, bool): The commits head reaches
# and base does not, oldest first, and whether the list holds only the newest
# of them.
def commit_range(repo_id, base, head):
    listed = mochi.git.commit.range(repo_id, base, head)
    if not listed:
        return ([], False)
    return (listed["commits"], listed["partial"])

# commit_history(repo_id, ref, path, limit) -> (list or None, bool or None):
# The commits of ref affecting path, newest first, and whether the walk
# stopped before searching all of the history; both None for a ref not found.
def commit_history(repo_id, ref, path, limit):
    listed = mochi.git.commit.history(repo_id, ref, path, limit)
    if listed == None:
        return (None, None)
    return (listed["commits"], listed["partial"])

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
        response = remote_request(repo["id"], "diff", body, peer)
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
        response = remote_request(repo["id"], "history", {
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
    # A large directory is listed a page at a time: after names the last entry
    # of the page before.
    window = tree_window(a.input("after", ""), a.input("limit", ""))
    if not window:
        return a.error.label(400, "errors.invalid_data")
    after, limit = window

    repo = get_repo(a)
    if not repo:
        combined = a.input("treepath", "")
        parts = combined.split("/", 1) if combined else []
        return proxy_read(a, "tree", {
            "ref": (parts[0] if parts and parts[0] else a.input("ref", "")),
            "path": (parts[1] if len(parts) > 1 else a.input("path", "")),
            "after": after,
            "limit": str(limit),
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
        response = remote_request(repo["id"], "tree", {
            "repository": repo["id"],
            "ref": ref,
            "path": path,
            "after": after,
            "limit": str(limit),
        }, peer)
        if not response.get("error"):
            return {"data": response}
        return remote_error(a, response)

    # Local repository
    tree = tree_page(repo["id"], ref, path, after, limit)
    if tree == None:
        # Check if ref exists by trying to get tree at root
        if path:
            if not tree_present(repo["id"], ref, ""):
                return a.error.label(404, "errors.ref_not_found", ref=ref)
            return a.error.label(404, "errors.path_not_found", path=path)
        if repository_empty(repo["id"]):
            # Empty repository is normal, return success with empty entries
            return {"data": {
                "ref": ref,
                "path": path,
                "entries": [],
                "more": False,
            }}
        return a.error.label(404, "errors.ref_not_found", ref=ref)

    return {"data": tree_answer(ref, path, tree)}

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
        response = remote_request(repo["id"], "blob", {
            "repository": repo["id"],
            "ref": ref,
            "path": path
        }, peer)
        if not response.get("error"):
            return {"data": response}
        # The owner's own refusal, as for every other read: it used to read
        # "file not found" whatever the owner said.
        return remote_error(a, response, 404, path=path)

    # Local repository
    blob = mochi.git.blob.get(repo["id"], ref, path)
    if not blob:
        # Check if ref exists
        if not tree_present(repo["id"], ref, ""):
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
        "raw": True,
    }}

# The most bytes the name a file is downloaded under keeps: what most file
# systems hold.
RAW_NAME = 255

# raw_name(path) -> string: The name a file downloads under: its own.
def raw_name(path):
    return safe_filename(path.split("/")[-1], "file", RAW_NAME)

# stream_header(repo_id, event, content, server) -> (stream, header): a stream
# to a repository's owner and the header it answers first, or (None, an error
# reply) where none opened or the header is not an object.
def stream_header(repo_id, event, content, server):
    peer = mochi.remote.peer(server) if server else None
    s = mochi.remote.stream(repo_id, "repositories", event, content, peer)
    if not s:
        return None, {"error": "errors.remote_connect_failed", "code": 503}
    head = s.read()
    if type(head) != "dict":
        return None, {"error": "errors.remote_request_failed", "code": 502}
    return s, head

# The most bytes a subscribed copy relays of one file from its owner, as for
# an archive: they come from another peer, which could otherwise stream
# without end.
raw_maximum = 1024 * 1024 * 1024

# Action: Download one file, its bytes as the repository holds them, of any
# size and encoding. The blob action's JSON carries text only, and only of a
# file under a megabyte, and the page rebuilt the file from that text.
def action_raw(a):
    repo = get_repo(a)
    if repo:
        repo_id = repo["id"]
        if not check_read_access(a, repo_id):
            return a.error.label(403, "errors.access_denied")
        is_remote = repo.get("owner", 1) == 0
        server = repo.get("server", "")
    else:
        # A repository this database holds no row for is the owner's to
        # answer, as for an archive; its event_raw checks access itself.
        repo_id = proxy_entity(a)
        if not repo_id:
            return a.error.label(404, "errors.repository_not_found")
        is_remote = True
        server = ""

    combined = a.input("rawpath", "")
    if is_remote:
        # The owner recombines a ref holding a slash, as for a blob.
        parts = combined.split("/", 1) if combined else []
        ref = parts[0] if parts and parts[0] else "HEAD"
        path = parts[1] if len(parts) > 1 else ""
    else:
        ref, path = resolve_ref(repo_id, combined)
    if not valid_ref(ref):
        return a.error.label(400, "errors.invalid_ref")
    if not path:
        return a.error.label(400, "errors.path_is_required")

    if is_remote:
        s, head = stream_header(repo_id, "raw", {"ref": ref, "path": path}, server)
        if not s:
            return a.error.label(head["code"], head["error"])
        if head.get("error"):
            return remote_error(a, head, 404, path=path)
        # The owner names the file's size before its bytes. The relay is held
        # to it, so a stream that ends short aborts the download rather than
        # saving part of the file as all of it, and a file past what is
        # relayed is refused before a byte is sent.
        size = head.get("size")
        if type(size) != "int" or size < 0:
            s.close()
            return a.error.label(502, "errors.remote_request_failed")
        if size > raw_maximum:
            s.close()
            return a.error.label(413, "errors.file_too_large", maximum=raw_maximum // (1024 * 1024))
        a.header("Content-Type", "application/octet-stream")
        a.header("Content-Disposition", disposition(raw_name(path)))
        a.write.stream(s, size=size, maximum=raw_maximum)
        return None

    if not mochi.git.blob.get(repo_id, ref, path):
        return a.error.label(404, "errors.file_not_found", path=path)
    # Never a type a browser would show in place: the bytes are whatever was
    # pushed, served from this app's own origin.
    a.header("Content-Type", "application/octet-stream")
    a.header("Content-Disposition", disposition(raw_name(path)))
    mochi.git.blob.write(repo_id, ref, path)
    return None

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

    # This action is public, so a signed-in caller waits archive_age between
    # requests; core meters a signed-out one by address. A request this server
    # relays to the owner is metered there.
    caller = a.user.identity.id if a.user and a.user.identity else ""
    if not is_remote and caller and archive_throttled(repo_id, caller):
        return a.error.label(429, "errors.too_many_requests")

    content_types = {
        "zip": "application/zip",
        "tar.gz": "application/gzip",
        "tar.bz2": "application/x-bzip2",
    }

    if is_remote:
        # Proxy to the owning peer over P2P. The peer resolves the ref, picks
        # the prefix, and streams archive bytes back; we relay the bytes to
        # the browser unchanged.
        s, head = stream_header(repo_id, "archive", {"ref": ref, "format": format}, server)
        if not s:
            return a.error.label(head["code"], head["error"])

        # Header message: error or {filename, ...}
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
        a.header("Content-Disposition", disposition(safe_filename(filename, "archive." + format)))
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
    a.header("Content-Disposition", disposition(safe_filename(filename, "archive." + format)))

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

# The people and groups the Access tab of a repository grants to, asked of the
# repository: a domain routed to one answers no class-level action. Its
# administrator alone sets its access, so only they are answered.
def action_repository_users_search(a):
    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")
    if not check_admin_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")
    return action_users_search(a)

def action_repository_groups(a):
    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")
    if not check_admin_access(a, repo["id"]):
        return a.error.label(403, "errors.access_denied")
    return action_groups(a)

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

# The seconds the clone dialog's git credential lasts.
TOKEN_CLONE = 365 * 86400

# Action: Mint the clone dialog's git credential for the repository once. A
# token's plaintext exists only at creation, so an existing one is reported as
# {existing: True} and the dialog shows the credential-less clone URL instead.
# The credential opens this repository alone, where core honours the binding,
# and lasts a year: the command it is written into is meant to be copied. Both
# answers carry its expiry. A longer-lived token, for every repository, is the
# dialog's named "create token".
def action_token_ensure(a):
    if not a.user:
        return a.error.label(401, "errors.not_logged_in")

    repo = get_repo(a)
    if not repo:
        return a.error.label(404, "errors.repository_not_found")

    name = a.input("name", "").strip()
    if not name or len(name) > 100:
        return a.error.label(400, "errors.token_name_is_too_long_max_100_characters")

    now = mochi.time.now()
    for existing in mochi.token.list() or []:
        expires = existing.get("expires") or 0
        if existing.get("entity") == repo["id"] and (expires == 0 or expires > now):
            return {"data": {"existing": True, "expires": expires}}

    expires = now + TOKEN_CLONE
    token = mochi.token.create(name, ["git"], expires, ":repository/git/*path", repo["id"])
    if not token:
        return a.error.label(500, "errors.failed_to_create_token")

    return {"data": {"token": token, "expires": expires}}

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

# A repository another app names may be hosted anywhere: a merge request in a
# shared project names its creator's. This server holds the git data only of
# a repository its caller owns here, so branches, diff, merge/check and merge
# ask any other of its host over P2P, as the caller, and answer as the local
# call does. The host's event handler checks the caller's own access, as it
# does for a subscribed copy's reads. Where the host cannot be asked or
# refuses, the answer is {"error": key, "code": status, "message": the key's
# text in the caller's language}.

# service_host(repo_id) -> (bool, peer): Whether the repository's git data is
# the caller's own here, and else the peer to ask: the one a subscribed copy
# was subscribed from, or None for core to find through the directory (a
# repository on this server is routed here without it).
def service_host(repo_id):
    row = mochi.db.row("select owner, server from repositories where id=?", repo_id)
    if row and row["owner"] == 1:
        return (True, None)
    server = row["server"] if row else ""
    return (False, mochi.remote.peer(server) if server else None)

# service_refusal(response) -> dict: A failed ask of a repository's host, as
# the service answers it.
def service_refusal(response):
    key = response.get("error")
    if type(key) != "string" or key not in REMOTE_ERRORS or response.get("transport"):
        key = "errors.remote"
    status = broadcast_integer(response.get("code"), 502)
    if status < 400 or status > 599 or status == 401:
        status = 502
    return {"error": key, "code": status, "message": mochi.app.label(key)}

def service_branches(s, params=None):
    """List branches for a repository, flagging the default one"""
    p = params or s
    repo_id = p.get("repo", "")
    if not mochi.text.valid(repo_id, "entity"):
        return None
    local, peer = service_host(repo_id)
    if not local:
        # A list, as the local answer, or None where the host could not be
        # asked: a caller from before this release reads None as no branches.
        response = part_gather(repo_id, "branches", {"repository": repo_id}, peer, "branches")
        listed = response.get("branches")
        if response.get("error") or type(listed) not in ("list", "tuple"):
            return None
        default = response.get("default")
        branches = []
        for b in listed:
            if type(b) == "dict" and type(b.get("name")) == "string":
                b["default"] = b["name"] == default
                branches.append(b)
        return branches
    branches = mochi.git.branches(repo_id)
    if not branches:
        return branches
    # A list, as the host's answer above is: core hands the app a tuple.
    branches = list(branches)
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

# The most entries the tree service lists in one answer for a caller that names
# no page; a larger directory is listed only a page at a time.
TREE_SERVICE = 10000

def service_tree(s, params=None):
    """List a directory at a ref. A caller naming after or limit gets that page,
    {"entries", "more"} and "next" where the core names it, which it sends back
    as after for the page that follows. A caller naming neither, as every
    caller from before pages, gets the entries as a list, gathered a page at a
    time, or None for a directory of more than TREE_SERVICE entries: the core
    refuses to list one that large whole, and its refusal would abort the
    caller's action."""
    p = params or s
    repo_id = p.get("repo", "")
    ref = p.get("ref", "") or "HEAD"
    path = p.get("path", "") or ""
    after = p.get("after")
    limit = p.get("limit")
    if after != None or limit != None:
        window = tree_window(after if after != None else "", limit)
        if not window:
            return None
        tree = tree_page(repo_id, ref, path, window[0], window[1])
        if tree == None:
            return None
        page = {"entries": tree["entries"] or [], "more": tree["more"]}
        if tree.get("next"):
            page["next"] = tree["next"]
        return page
    entries = []
    after = ""
    for _ in range(TREE_SERVICE // TREE_PAGE + 1):
        tree = tree_page(repo_id, ref, path, after, TREE_PAGE)
        if tree == None:
            return None
        entries.extend(tree["entries"] or [])
        if not tree["more"]:
            return entries
        if len(entries) >= TREE_SERVICE or not tree["entries"]:
            return None
        after = tree.get("next") or tree["entries"][-1]["name"]
    return None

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
    mode = p.get("mode", "")
    if not mochi.text.valid(repo_id, "entity"):
        return None
    local, peer = service_host(repo_id)
    if not local:
        return service_diff_remote(repo_id, base, head, mode, peer)
    # "diverged" compares from where head left base, so a merge request shows
    # only its own changes and not, reversed, what landed on base since. A
    # caller that names no mode gets the direct comparison it always had.
    if mode == "diverged":
        start = mochi.git.merge.base(repo_id, base, head)
        if start:
            base = start
    return mochi.git.diff(repo_id, base, head)

# service_diff_remote(repo_id, base, head, mode, peer) -> string or dict: The
# host's diff, as the local one: from where head left base when diverged, and
# from base itself where the two share no history.
def service_diff_remote(repo_id, base, head, mode, peer):
    body = {"repository": repo_id, "base": base, "head": head, "mode": "diverged" if mode == "diverged" else "direct", "path": "", "commits": ""}
    response = remote_request(repo_id, "diff", body, peer)
    if response.get("error") == "errors.no_common_history":
        body["mode"] = "direct"
        response = remote_request(repo_id, "diff", body, peer)
    if response.get("error"):
        return service_refusal(response)
    if type(response.get("diff")) != "string":
        return service_refusal({})
    return response["diff"]

def service_can_merge(s, params=None):
    """Check if branches can be merged cleanly"""
    p = params or s
    repo_id = p.get("repo", "")
    source = p.get("source", "")
    target = p.get("target", "")
    if not mochi.text.valid(repo_id, "entity"):
        return None
    local, peer = service_host(repo_id)
    if not local:
        response = remote_request(repo_id, "merge/check", {"source": source, "target": target}, peer)
        # The core's own refusal of two branches with no history in common is
        # an answer, as it is from the local call.
        if response.get("error") and response.get("error") != "no common ancestor":
            return service_refusal(response)
        return response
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
    if not mochi.text.valid(repo_id, "entity"):
        return None
    local, peer = service_host(repo_id)
    if not local:
        # The host's event_merge checks the caller's write and the branch's
        # writers, as core does for the local call.
        response = remote_request(repo_id, "merge", {
            "source": source,
            "target": target,
            "message": message,
            "method": method,
            "author": {"name": author_name, "email": author_email},
        }, peer)
        if response.get("error"):
            return service_refusal(response)
        return response
    # As the host's event_merge refuses it: core raises for a method it does
    # not know, which aborted the calling app's action.
    if method not in ["merge", "squash", "rebase"]:
        return service_refusal({"error": "errors.invalid_data", "code": 400})
    problem = merge_refs(repo_id, source, target)
    if problem:
        return service_refusal(problem)
    answer = mochi.git.merge.perform(repo_id, source, target, message, author_name, author_email, method)
    problem = merge_refusal(answer)
    if problem:
        return service_refusal(problem)
    return answer

# merge_answers() -> whether core's mochi.git.merge.perform judges the identity
# it is given (an eighth argument) under the push lock its branch's move holds,
# and answers a source or target that does not resolve, branches with no
# history in common and a branch the identity may not write to as {"success":
# False, "error": key} rather than raising. It shipped in the release that
# added mochi.lock; an older core refuses an eighth argument rather than
# ignoring it, so a wrong answer here fails closed.
def merge_answers():
    return hasattr(mochi, "lock")

# merge_refs(repo_id, source, target) -> a refusal ({"error", "code"}), or None
# where source and target are refs, and on a core that raises for either
# missing (merge_answers), where source names a commit and target a branch: a
# raise leaves a requester with no answer and aborts a calling app's action.
def merge_refs(repo_id, source, target):
    if type(source) != "string" or type(target) != "string" or not valid_ref(source) or not valid_ref(target):
        return {"error": "errors.invalid_ref", "code": 400}
    if merge_answers():
        return None
    if not commit_sha(repo_id, source):
        return {"error": "errors.ref_not_found_remote", "code": 404}
    for branch in mochi.git.branches(repo_id) or []:
        if branch.get("name") == target:
            return None
    return {"error": "errors.ref_not_found_remote", "code": 404}

# merge_refusal(answer) -> the refusal ({"error", "code"}) a requester is told
# for a merge mochi.git.merge.perform would not make, or None for any other
# answer, which goes back as it is: a merge made, or its conflicts.
def merge_refusal(answer):
    key = answer.get("error") if type(answer) == "dict" else None
    # label-ok: core's refusals, mapped here to the app's own labels
    if key in ("errors.source_not_found", "errors.target_not_found"):
        return {"error": "errors.ref_not_found_remote", "code": 404}
    if key == "errors.no_common_ancestor":
        return {"error": "errors.no_common_ancestor", "code": 409}
    if key == "errors.branch_protected":
        return {"error": "errors.branch_protected", "code": 403}
    return None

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

    # No server: the recommendations service lists repositories hosted
    # anywhere, not on its own server, so subscribing finds each through its
    # own directory entry.
    recommendations = []
    for item in items:
        entity_id = item.get("entity", "")
        if entity_id and entity_id not in existing_ids:
            recommendations.append({
                "id": entity_id,
                "name": item.get("name", ""),
                "blurb": item.get("blurb", ""),
                "fingerprint": mochi.entity.fingerprint(entity_id),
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

    # A pasted address is probed; probe answers the repository itself, and a
    # search answers a list.
    if "/repositories/" in search:
        found = action_probe(a)
        if type(found) == "dict" and type(found.get("data")) == "dict" and found["data"].get("id"):
            return {"data": {"results": [found["data"]]}}
        return found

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
        response = remote_request(link_repo, "info", {"repository": link_repo}, link_peer)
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

    response = remote_request(repo_id, "info", {"repository": repo_id}, peer)
    if response.get("error"):
        return a.error.label(404, "errors.repository_not_found")

    # A fingerprint the directory did not know is the owner's to resolve: the
    # id it answers with names the repository, provided its fingerprint is the
    # one the link carried.
    if not mochi.text.valid(repo_id, "entity"):
        answered = response.get("id")
        if not mochi.text.valid(answered or "", "entity") or mochi.entity.fingerprint(answered) != repo_id.replace("-", ""):
            return a.error.label(404, "errors.repository_not_found")
        repo_id = answered

    # The repository itself, as a mochi:// link answers: both clients read it
    # flat, and action_search wraps it in its results.
    return {"data": {
        "id": repo_id,
        "name": remote_field("name", response.get("name"), ""),
        "description": remote_field("description", response.get("description"), ""),
        # Derived from the entity id we resolved, not taken from the peer.
        "fingerprint": mochi.entity.fingerprint(repo_id) or "",
        "class": "repository",
        "server": server,
        "remote": True
    }}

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
        response = remote_request(repo_id, "info", {"repository": repo_id}, peer)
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
        # Whether it clones without a token: a reader's clone dialog offers
        # the plain address only then.
        "allow_read": repository_shared(repo["id"]),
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
# Answer an update broadcast for a repository we do not hold as a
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

    # Get branches, the whole list or one part of it. Fault point
    # "fail/branches": the owner answers as a broken or hostile one may, each
    # of a comma-separated list: "whole" the whole list without parts, as an
    # owner from before them; "number" a branch named by a number; "default" a
    # default branch that is a list.
    faults = development("fail/branches", "").split(",")
    branches = mochi.git.branches(repo_id) or []
    default = mochi.git.branch.default.get(repo_id)
    if "default" in faults:
        default = [default]
    part = e.content("part")
    if part != None and "whole" not in faults:
        if not part_cursor(part, "branches"):
            e.stream.write({"error": "errors.invalid_data", "code": 400})
            return
        branches, next = part_slice(branches, "branches", part)
        if "number" in faults:
            branches = list(branches) + [{"name": 5}]
        reply = {"branches": branches, "default": default, "part": part}
        if next:
            reply["next"] = next
        e.stream.write(reply)
        return
    if "number" in faults:
        branches = list(branches) + [{"name": 5}]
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
        tags = mochi.git.tags(repo_id, after=after, limit=development("parts/rows", PART_ROWS) + 1) or []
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
    # The page the reader asked for. A requester from before pages sends
    # neither, and gets the first page.
    window = tree_window(event_text(e, "after"), event_text(e, "limit"))
    if not window:
        e.stream.write({"error": "errors.invalid_data", "code": 400})
        return
    after, limit = window

    tree = tree_page(repo_id, ref, path, after, limit)
    if tree == None:
        # An empty repository has nothing to list; anything else is a ref or
        # path that does not exist, and the subscriber shows that rather than
        # an empty listing.
        if repository_empty(repo_id):
            e.stream.write({"ref": ref, "path": path, "entries": [], "more": False})
            return
        e.stream.write({"error": "errors.ref_not_found_remote", "code": 404})
        return
    e.stream.write(tree_answer(ref, path, tree))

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
        "raw": True,
    })

# Handle P2P request for one file's bytes: a header message naming the file,
# then the bytes as the repository holds them, as event_archive sends.
def event_raw(e):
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

    blob = mochi.git.blob.get(repo_id, ref, path)
    if not blob:
        e.stream.write({"error": "errors.file_not_found", "code": 404})
        return

    # Fault point "fail/raw": the size the header names is not the file's, as
    # a broken or hostile owner's may be: "short" names one byte more than is
    # sent, "huge" more than a relay takes, and "text" a size that is no number.
    size = blob.get("size", 0)
    fault = development("fail/raw", "")
    if fault == "short":
        size += 1
    elif fault == "huge":
        size = raw_maximum + 1
    elif fault == "text":
        size = "large"
    e.stream.write({"name": raw_name(path), "size": size})
    mochi.git.blob.write(repo_id, ref, path, e.stream)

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

    # Fault point "fail/archive": "header" answers a header that is not a
    # dict, as a broken or hostile owner may.
    if development("fail/archive", "") == "header":
        e.stream.write(["not", "a", "header"])
        return

    commits = mochi.git.commit.list(repo_id, ref, 1, 0)
    if not commits:
        # A key, not prose: the subscriber resolves it in its own language. The
        # ref cannot ride along - the stream carries no arguments - so this uses
        # the unparameterised key rather than one whose {ref} would render empty.
        e.stream.write({"error": "errors.ref_not_found_remote", "code": 404})
        return
    sha = commits[0]["sha"]

    # A subscriber's request builds the archive here, so it is metered here
    # too, once its ref resolves to something to build: by the network it came
    # from, or its relay (archive_sender), since each new identity or peer
    # would otherwise bring a clock of its own, and one clock for every peer
    # would let any reader keep the others refused; that one clock is kept
    # only where core names no network.
    if archive_throttled(repo_id, archive_sender(e)):
        e.stream.write({"error": "errors.too_many_requests", "code": 429})
        return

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
    # passes for it: the merge names the sender, whom core judges under the
    # lock its move of the branch holds. An older core judges no identity it
    # is given, so the sender is asked for here, in a call of its own.
    sender = requester if mochi.text.valid(requester, "entity") else ""
    if not merge_answers() and not mochi.git.branch.writable(repo_id, target, sender):
        e.stream.write({"error": "errors.branch_protected", "code": 403})
        return

    message = event_text(e, "message") or "Merge branch"
    method = event_text(e, "method") or "merge"
    if method not in ["merge", "squash", "rebase"]:
        e.stream.write({"error": "errors.invalid_data", "code": 400})
        return
    author_name, author_email = merge_author(e.content("author"))

    problem = merge_refs(repo_id, source, target)
    if problem:
        e.stream.write(problem)
        return
    if merge_answers():
        answer = mochi.git.merge.perform(repo_id, source, target, message, author_name, author_email, method, sender)
    else:
        answer = mochi.git.merge.perform(repo_id, source, target, message, author_name, author_email, method)
    e.stream.write(merge_refusal(answer) or answer)

# Whether two branches merge cleanly, asked over P2P by the repositories
# service of a caller whose server does not hold the repository: the answer
# mochi.git.merge.check gives here, read access required.
def event_merge_check(e):
    repo_id = e.header("to")
    requester = e.header("from")

    repo = mochi.db.row("select id from repositories where id=? and owner=1", repo_id)
    if not repo:
        e.stream.write({"error": "errors.repository_not_found", "code": 404})
        return

    if not allowed(requester, repo_id, "read"):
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
    # Core aborts the check on a branch it cannot resolve, which would leave
    # the requester with no answer at all.
    if not commit_sha(repo_id, source) or not commit_sha(repo_id, target):
        e.stream.write({"error": "errors.ref_not_found_remote", "code": 404})
        return

    e.stream.write(mochi.git.merge.check(repo_id, source, target))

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
    response = remote_request(e.entity, "info", {"repository": e.entity}, peer)
    if response.get("error"):
        return
    mochi.db.execute("update repositories set name=?, path=?, description=?, default_branch=?, updated=? where id=?",
        remote_field("name", response.get("name"), row["name"]),
        remote_field("path", response.get("path"), row.get("path", "")),
        remote_field("description", response.get("description"), row["description"]),
        remote_field("default_branch", response.get("default_branch"), row["default_branch"]),
        broadcast_integer(response.get("updated"), 0) or mochi.time.now(), e.entity)
    mochi.broadcast.touch(e.entity)
    notify_websocket(e.entity)
