# Mochi Feeds app
# Copyright © 2026 Mochisoft OÜ
# SPDX-License-Identifier: AGPL-3.0-only
# This file is part of Mochi, licensed under the GNU AGPL v3 with the
# Mochi Application Interface Exception - see license.txt and license-exception.md.

# decimal(value) -> bool: whether value is a non-empty ASCII decimal string.
# This is what .isdigit() was reached for, but isdigit() also accepts Unicode
# digit forms (Arabic-Indic "٣", Devanagari "३") that int() rejects,
# which aborts the action as a 500 instead of taking the guard's else branch.
def decimal(value):
    if not value:
        return False
    for c in value.elems():
        if c not in "0123456789":
            return False
    return True

# A peer-supplied numeric field reduced to a real number. Comparing a string
# against an int raises in Starlark and aborts the handler; a non-number becomes
# the default instead (#315).
def number(value, default=0):
    if type(value) in ("int", "float"):
        return value
    return default

# clamped_score(value, default) -> a peer-supplied credibility or novelty: an
# int held to 0-100, anything else the default. The sorts do arithmetic on it,
# so a string would abort them, and an absurd number would pin the sender's
# posts to the top of the interest sort. Every path that stores one (the post,
# novelty and credibility events and schema_import) reads it through this.
def clamped_score(value, default=100):
    if type(value) != "int":
        return default
    return min(max(value, 0), 100)

# clamped_relevance(value) -> a peer-supplied tag relevance: a number held to
# 0-100, anything else 0.
def clamped_relevance(value):
    if type(value) not in ("int", "float"):
        return 0.0
    return min(max(value, 0), 100)

# The sources a tag comes from: a person, the AI tagger, a feed's RSS items.
TAG_SOURCES = ("manual", "ai", "rss")

# tag_source(value) -> a peer-supplied tag source: one of TAG_SOURCES, else
# "manual".
def tag_source(value):
    return value if type(value) == "string" and value in TAG_SOURCES else "manual"

# tag_text(value) -> a peer-supplied tag id, qid or author: text, else empty.
def tag_text(value):
    return value if type(value) == "string" else ""

# row_time(value, oldest) -> a peer-supplied timestamp: an int from oldest to a
# day from now, else None. A post dated years ahead would stay first in every
# reader's list for good.
def row_time(value, oldest):
    if type(value) != "int":
        return None
    if value > mochi.time.now() + 86400 or value < oldest:
        return None
    return value

# post_checked(post, oldest) -> the body, times and counts of a post a peer
# sent, checked as every path that stores one checks them (event_post_create,
# schema_import), or None when the post is to be refused: body text, created
# an int from oldest to a day ahead, updated and edited ints in that window
# (else created and 0), up and down non-negative ints (else 0).
def post_checked(post, oldest):
    body = post.get("body")
    if type(body) != "string" or not mochi.text.valid(body, "text"):
        return None
    created = row_time(post.get("created"), oldest)
    if created == None:
        return None
    updated = row_time(post.get("updated"), 0)
    edited = row_time(post.get("edited"), 0)
    up = post.get("up")
    down = post.get("down")
    return {
        "body": body,
        "created": created,
        "updated": updated if updated != None else created,
        "edited": edited if edited != None else 0,
        "up": up if type(up) == "int" and up >= 0 else 0,
        "down": down if type(down) == "int" and down >= 0 else 0,
    }

# comment_checked(comment, oldest) -> the name, body and times of a comment a
# peer sent, checked as every path that stores one checks them
# (event_comment_create, schema_import), or None when the comment is to be
# refused: name a line, body text, subscriber a string, created an int from
# oldest to a day ahead, edited an int in that window (else 0).
def comment_checked(comment, oldest):
    name = comment.get("name")
    body = comment.get("body")
    subscriber = comment.get("subscriber")
    if type(name) != "string" or not mochi.text.valid(name, "line"):
        return None
    if type(body) != "string" or not mochi.text.valid(body, "text"):
        return None
    if type(subscriber) != "string" or len(subscriber) > 2048:
        return None
    created = row_time(comment.get("created"), oldest)
    if created == None:
        return None
    edited = row_time(comment.get("edited"), 0)
    return {"name": name, "body": body, "subscriber": subscriber, "created": created, "edited": edited if edited != None else 0}


# Largest id list bound into one statement. An "id in (?, ?, ...)" clause built
# from a row count grows with the data, and past SQLite's bound-parameter
# ceiling the statement fails outright rather than doing less work, so the ids
# are applied in fixed batches. schedule_scores_refresh already uses limit 500.
BATCH = 500

# Ceiling on a peer-supplied id list, so one event cannot ask this host to
# rewrite an unbounded number of rows.
POSTS_MAXIMUM = 5000


# chunks(items, size) -> list of lists: items split into runs of at most size.
def chunks(items, size):
	out = []
	for i in range(0, len(items), size):
		out.append(items[i:i + size])
	return out


# Block-level and line-break HTML tags whose boundary is a visual break. When
# stripping tags we emit a newline for these so adjacent blocks don't run
# together (e.g. "...benefits.</p><p>While..." must not become
# "...benefits.While..."). Every other tag is inline and simply removed.
strip_html_breaks = [
	"p", "br", "div", "li", "ul", "ol", "dl", "dd", "dt", "tr", "hr", "pre",
	"h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "section", "article",
	"header", "footer", "figure", "figcaption", "table",
]

# remote_status is the status a far end's refusal is answered with here: its
# own code when that is an error status, else [code]. A 401 becomes 502: to
# every client of this server 401 means the caller's own session has ended,
# and a peer's answer says nothing about that session.
def remote_status(response, code=502):
	status = response.get("code", code)
	if type(status) == "float":
		status = int(status)
	if type(status) != "int" or status < 400 or status > 599:
		return code
	if status == 401:
		return 502
	return status

# remote_error: a core transport failure (marked "transport") becomes a
# translated generic error with the detail logged; a far-end app answer passes
# through with its label, under remote_status.
def remote_error(a, response, code=502):
	fail(a, remote_failure(response, code))

# remote_failure is a remote's refusal as the (status, label) a helper
# answers: the remote sends a stable label key, localised in the caller's
# language.
def remote_failure(response, code=502):
	if response.get("transport"):
		mochi.log.info("Remote transport error: %s", response.get("error", ""))
		return (remote_status(response, code), "errors.remote")
	return (remote_status(response, code), remote_key(response.get("error")))

# remote_key(value) -> the label a far end's refusal is shown under: its own key
# when that names one of this app's error labels, else errors.remote. The key is
# the peer's to choose, so a non-string, which aborted the action as a 500, or a
# key no label answers, which put the peer's own text in front of the user, is
# not shown. mochi.app.label answers an unknown key with the key itself.
def remote_key(value):
	if type(value) != "string" or not value.startswith("errors.") or len(value) > 100:
		return "errors.remote"
	if mochi.app.label(value) == value:
		return "errors.remote"
	return value

# fail answers a helper's refusal, (status, label), as an action's error.
def fail(a, failure):
	a.error.label(failure[0], failure[1])

# printable answers imported text as a subscriber accepts it: a tab becomes a
# space and any other control character but a line break is dropped, since a
# subscriber refuses a post or comment whose body holds one.
def printable(text):
	if not text:
		return text
	text = text.replace("\t", " ")
	if mochi.text.valid(text, "text") or len(text) > 1000000:
		return text
	return "".join([c for c in text.codepoints() if c == "\n" or c == "\r" or (ord(c) >= 32 and (ord(c) < 127 or ord(c) > 159))])

def strip_html(text):
	if not text:
		return ""
	result = []
	tag = []
	in_tag = False
	for i in range(len(text)):
		c = text[i]
		if in_tag:
			if c == ">":
				in_tag = False
				# Tag name: drop a leading "/" (closing tag), then cut at the first
				# space or "/" so attributes and self-closing slashes are ignored.
				name = "".join(tag).strip()
				if name.startswith("/"):
					name = name[1:]
				cut = len(name)
				for j in range(len(name)):
					if name[j] == " " or name[j] == "\t" or name[j] == "\n" or name[j] == "/":
						cut = j
						break
				if name[:cut].lower() in strip_html_breaks:
					result.append("\n")
			else:
				tag.append(c)
		elif c == "<" and i + 1 < len(text) and (text[i + 1].isalpha() or text[i + 1] in "/!?"):
			# A tag opens only where HTML opens one: "<" before a letter, "/",
			# "!" or "?". Any other "<", and any ">" outside a tag, is text, so
			# "3 < 5" in a plain-text title survives.
			in_tag = True
			tag = []
		else:
			result.append(c)
	out = decode_entities("".join(result))
	# Collapse multiple blank lines into at most two newlines
	while "\n\n\n" in out:
		out = out.replace("\n\n\n", "\n\n")
	return out.strip()

# A feed or item title as one line of plain text. An Atom title of type "html"
# arrives as markup, so it is stripped like a description, and the breaks that
# block tags leave are folded into single spaces.
def strip_title(text):
	return " ".join(strip_html(text).split())

# Decode the HTML entities a feed is likely to carry. Shared by strip_html and
# by attribute reads, which see the same escaping inside a quoted value.
def decode_entities(out):
	out = out.replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">")
	out = out.replace("&quot;", "\"").replace("&#39;", "'").replace("&apos;", "'")
	out = out.replace("&#038;", "&").replace("&nbsp;", " ")
	return out

# The value of `name` on an HTML tag, or "" when absent. Matches only a real
# attribute: the name must start the tag or follow whitespace, so `title=` is
# not found inside `data-title=`. Whitespace either side of the `=` and either
# quote style are accepted, all of which HTML permits.
def html_attribute(tag, name):
	low = tag.lower()
	size = len(tag)
	value_at = -1
	search = 0
	for _ in range(size):
		found = low.find(name, search)
		if found < 0:
			return ""
		starts_attribute = found == 0 or low[found - 1] == " " or low[found - 1] == "\t" or low[found - 1] == "\n"
		after = skip_spaces(tag, found + len(name))
		if starts_attribute and after < size and tag[after] == "=":
			value_at = after + 1
			break
		search = found + 1
	if value_at < 0:
		return ""
	value_at = skip_spaces(tag, value_at)
	if value_at >= size:
		return ""
	quote = tag[value_at]
	if quote != "\"" and quote != "'":
		return ""
	close = tag.find(quote, value_at + 1)
	if close < 0:
		return ""
	return decode_entities(tag[value_at + 1:close]).strip()

# Index of the first non-whitespace character at or after `start`.
def skip_spaces(text, start):
	at = start
	for _ in range(len(text)):
		if at < len(text) and (text[at] == " " or text[at] == "\t" or text[at] == "\n"):
			at = at + 1
		else:
			break
	return at

# The alt/title text of the first image in an HTML fragment, or "". Prefers
# `title`, which is where a web comic puts its punchline.
def image_alt_text(html):
	if not html:
		return ""
	low = html.lower()
	start = low.find("<img")
	if start < 0:
		return ""
	end = low.find(">", start)
	if end < 0:
		return ""
	tag = html[start:end]
	title = html_attribute(tag, "title")
	if title:
		return title
	return html_attribute(tag, "alt")

# feed_find(identifier) -> the feeds row whose id, or failing that whose
# fingerprint, is identifier, or None. The one lookup of a feed by either,
# behind get_feed, feed_by_id and the routes that take a feed's address.
def feed_find(identifier):
    if type(identifier) != "string" or not identifier:
        return None
    row = mochi.db.row("select * from feeds where id=?", identifier)
    if not row:
        row = mochi.db.row("select * from feeds where fingerprint=?", identifier)
    return row

# Helper: Get feed from request input, validating it exists
def get_feed(a):
    return feed_find(a.input("feed"))

# Helper: Build a map of qid -> weight from user interests
def get_interest_map():
	interests = mochi.interests.list()
	m = {}
	for i in interests:
		m[i["qid"]] = i["weight"]
	return m

# Helper: Annotate tags that match a user interest with the interest weight
def enrich_tags(tags, interest_map):
	for t in tags:
		qid = t.get("qid", "")
		if qid and qid in interest_map:
			t["interest"] = interest_map[qid]
	return tags

# Access level hierarchy: comment > react > view
# Each level grants access to that operation and all operations below it.
# "none" explicitly blocks all access (stored as deny rules for all levels).
ACCESS_LEVELS = ["view", "react", "comment"]

# access_ceiling sets a subject's level on a resource as a ceiling: an allow
# for every operation the level includes and a deny for every one above it, so
# "none" denies all three. A single allow for the level left the operations
# above it to broader rules - the + comment grant, a group, the implicit
# subscriber grant - and "View only" commented. action_access_set and the step
# that rewrites levels stored before this share it. A group's "none" is a
# single "*" deny instead: core takes a group's "*" deny as a veto over every
# group's grant on the resource, where its denies of the three levels lost to
# another of the member's groups allowing one.
def access_ceiling(subject, resource, level, granter):
	if subject.startswith("@") and level == "none":
		# In one write where core offers it, so a failure part way cannot
		# leave the group with some of its rules or none.
		if hasattr(mochi.access, "replace"):
			mochi.access.replace(subject, resource, {"*": False}, granter)
			return
		for op in ACCESS_LEVELS + ["*"]:
			mochi.access.revoke(subject, resource, op)
		mochi.access.deny(subject, resource, "*", granter)
		return
	for op in ACCESS_LEVELS + ["*"]:
		mochi.access.revoke(subject, resource, op)
	top = ACCESS_LEVELS.index(level) if level in ACCESS_LEVELS else -1
	for i in range(len(ACCESS_LEVELS)):
		if i <= top:
			mochi.access.allow(subject, resource, ACCESS_LEVELS[i], granter)
		else:
			mochi.access.deny(subject, resource, ACCESS_LEVELS[i], granter)

# access_fold turns a resource's rules into one row per subject, the row the
# access list shows: the subject's widest allow (* above manage above the
# levels, highest level first), or "none" with grant 0 when it holds no allow,
# a group's single "*" deny among them. A ceiling is several rows, and the
# clients show the first row they get for a subject.
def access_fold(rules):
	ranks = {"*": 100, "manage": 50}
	for i in range(len(ACCESS_LEVELS)):
		ranks[ACCESS_LEVELS[i]] = i
	chosen = {}
	order = []
	for rule in rules or []:
		subject = rule.get("subject", "")
		if subject not in chosen:
			chosen[subject] = rule
			order.append(subject)
			continue
		best = chosen[subject]
		if not rule.get("grant"):
			continue
		if not best.get("grant") or ranks.get(rule.get("operation"), -1) > ranks.get(best.get("operation"), -1):
			chosen[subject] = rule
	folded = []
	for subject in order:
		rule = chosen[subject]
		if not rule.get("grant"):
			rule = dict(rule)
			rule["operation"] = "none"
			rule["grant"] = 0
		folded.append(rule)
	return folded

# access_veto gives each group holding no allow on a feed this user owns the
# single "*" deny a group's "none" is (access_ceiling), for the none stored
# before as a deny of each level.
def access_veto():
	for row in mochi.db.rows("select id from feeds") or []:
		if len(mochi.entity.get(row["id"])) == 0:
			continue
		resource = "feed/" + row["id"]
		groups = {}
		for rule in mochi.access.list.resource(resource) or []:
			subject = rule.get("subject", "")
			if subject.startswith("@"):
				groups.setdefault(subject, []).append(rule)
		for subject, rules in groups.items():
			if any([rule.get("grant") for rule in rules]):
				continue
			if len(rules) == 1 and rules[0].get("operation") == "*":
				continue
			access_ceiling(subject, resource, "none", rules[0].get("granter", ""))

# access_rewrite re-sets every subject holding an allow on a feed this user
# owns as a ceiling at the highest level it is allowed, for the levels stored
# as a single allow before levels were ceilings. A subject holding a * row (the
# owner) keeps its rules, and so does one holding only denies (already "none").
def access_rewrite():
	for row in mochi.db.rows("select id from feeds") or []:
		if len(mochi.entity.get(row["id"])) == 0:
			continue
		resource = "feed/" + row["id"]
		subjects = {}
		order = []
		for rule in mochi.access.list.resource(resource) or []:
			subject = rule.get("subject", "")
			if subject not in subjects:
				subjects[subject] = []
				order.append(subject)
			subjects[subject].append(rule)
		for subject in order:
			rules = subjects[subject]
			if any([rule.get("operation") == "*" for rule in rules]):
				continue
			top = None
			for rule in rules:
				if rule.get("grant") and rule.get("operation") in ACCESS_LEVELS:
					if top == None or ACCESS_LEVELS.index(rule["operation"]) > ACCESS_LEVELS.index(top["operation"]):
						top = rule
			if top == None:
				continue
			access_ceiling(subject, resource, top["operation"], top.get("granter", ""))

# Helper: Check if current user has access to perform an operation
# Uses hierarchical access levels: comment grants react+view, react grants view.
# Users with "manage" or "*" permission automatically have all permissions.
# Subscribers get implicit view/react/comment access where no rule decides it.
# access_denied: a deny row naming this subject on this operation, or on every
# operation - what access/set writes above a level, and what a reply from
# another network is held to.
def access_denied(user_id, resource, operation):
    for rule in (mochi.access.list.resource(resource) or []):
        if rule.get("subject") == user_id and rule.get("operation") in (operation, "*") and not rule.get("grant"):
            return True
    return False

# access_decided reports whether a rule settles operation for user on the
# resource: one naming the user, a group they belong to, their role, + or *,
# for the operation or for every operation, on the resource or above it. A
# check answers only allow or deny, so after it refuses, a matching rule means
# the refusal is the rules' and stands; the implicit subscriber grant is for
# an operation no rule decides. Reading only the rows naming the user let a
# subscriber in a group, or anyone signed in, set to view comment anyway.
# Core decides it itself where it offers mochi.access.decide, walking just
# what its checks walk; an older core's rules are read here, on the resource
# alone, without the roles.
def access_decided(user, resource, operation):
    if hasattr(mochi.access, "decide"):
        return mochi.access.decide(user, resource, operation) != None
    subjects = {user: True, "+": True, "*": True}
    for group in mochi.group.memberships(user) or []:
        subjects["@" + group] = True
    for rule in mochi.access.list.resource(resource) or []:
        if subjects.get(rule.get("subject")) and rule.get("operation") in (operation, "*"):
            return True
    return False

def check_access(a, feed_id, operation):
    user = None
    if a.user and a.user.identity:
        user = a.user.identity.id
    return check_access_user(user, feed_id, operation)

# feed_managed answers whether the caller may manage the routed feed: its owner
# whatever the access table holds, and anyone the rules give manage. a.owner is
# core's answer for the routed entity against the authenticated caller, so the
# owner never depends on a row an access action could delete.
def feed_managed(a, feed):
    if a.owner and a.entity and a.entity["id"] == feed["id"]:
        return True
    return check_access(a, feed["id"], "manage")

# check_access for a user named by their identity, or None for an anonymous
# caller: what an app's function, which has no request, checks with.
def check_access_user(user, feed_id, operation):
    resource = "feed/" + feed_id

    # One call, not five. Each mochi.access.check pays a fixed per-call cost in
    # core - a users.db identity lookup, a db_app_system open, access_setup, a
    # db_user open and a group_memberships walk - and only the resource x
    # operation x subject select is genuinely per-operation. check.any settles
    # each operation exactly as a separate call would, in the same order and
    # over the same resource hierarchy, so the answer is unchanged; only the
    # subject list is built once. This runs per row on the list handlers.
    #
    # ACCESS_LEVELS is ordered lowest to highest: ["view", "react", "comment"],
    # so the tail from the operation's index up grants it.
    operations = ["manage", "*"]
    if operation in ACCESS_LEVELS:
        operations = operations + ACCESS_LEVELS[ACCESS_LEVELS.index(operation):]
    if mochi.access.check.any(user, resource, operations):
        return True

    # Subscribers get implicit access to view/react/comment where no rule
    # decides it - a deny for them, their group, + or * wins over the
    # subscription.
    if operation in ["view", "react", "comment"] and user:
        if mochi.db.exists("select 1 from subscribers where feed=? and id=?", feed_id, user) and not access_decided(user, resource, operation):
            return True

    return False

# check_event_access(user, feed_id, operation): check_access_user, under the
# name the event handlers use for the peer an event's header names. One body,
# so the app's authorization cannot drift between the two.
check_event_access = check_access_user

# Helper: Broadcast event to all subscribers of a feed via the durable
# broadcast log. Sequence + log + gap-detection live in core.
def broadcast_event(feed_id, event, data, exclude=None):
    if not feed_id:
        return
    subscribers = mochi.db.rows("select id from subscribers where feed=?", feed_id)
    subscriber_ids = [sub["id"] for sub in subscribers]
    mochi.broadcast.send(feed_id, feed_id, subscriber_ids, "feeds", event, data, exclude or "")

# error_message_timeout: core calls this when a fan-out to a subscriber aged
# out undelivered. Remove them only when the directory shows no host left
# (locations == 0) - definitely gone, not a transient outage or a server
# migration in progress.
def error_message_timeout(e):
    if e.detail.get("locations", 1) != 0:
        return
    subscriber_remove(e.entity)

# error_subscriber_unreachable: core suspended this subscriber - every
# delivery across the whole evict window failed with no contradicting
# success - and asks us to drop them so fan-out stops paying for a dead
# host. If they return, they re-subscribe.
def error_subscriber_unreachable(e):
    subscriber_remove(e.entity)

# subscriber_remove drops every subscription a gone subscriber holds and
# refreshes the affected feeds' counts.
def subscriber_remove(subscriber):
    affected = mochi.db.rows("select distinct feed from subscribers where id=?", subscriber)
    mochi.db.execute("delete from subscribers where id=?", subscriber)
    for r in affected:
        mochi.db.execute("update feeds set subscribers=(select count(*) from subscribers where feed=?), updated=? where id=?", r["feed"], mochi.time.now(), r["feed"])

# error_broadcast_gap: core calls this when an unfillable broadcast gap was
# skipped and events were permanently lost. broadcast/resync can't replay a
# pruned gap, so pull a fresh full snapshot.
def error_broadcast_gap(e):
    request_resync(e.entity)


# idle_resync_age: idle time without any applied broadcast before the next view
# re-subscribes. Matches core's broadcast_log_age - past it the owner's replay
# log cannot cover us.
idle_resync_age = 7 * 86400

# The seconds within which request_resync starts no second pull of a feed.
RESYNC_THROTTLE = 60

# request_resync pulls a fresh schema dump from the owner when an incoming event
# references data we lack; subscribers only, throttled to once per
# RESYNC_THROTTLE seconds per feed. name, when given, asks for the first part as a subscriber of that
# name, which the owner registers before it reads the part. One that cannot
# start now is put off rather than dropped, unless defer is False: a
# subscription still filling asks again by itself (schedule_fill).
def request_resync(feed_id, name=None, defer=True):
    """Returns True iff every part of a fresh schema was fetched and applied
    within this call. A pull that runs out of time is continued by
    schedule_schema; one that fails waits for the next resync."""
    row = mochi.db.row("select server, synced from feeds where id=?", feed_id)
    if not row:
        return False
    # Owners are the canonical source; subscribers are the ones who can
    # be out of sync. A subscribed feed has a non-empty server set when
    # the local user joined via action_subscribe.
    if not row["server"]:
        return False
    now = mochi.time.now()
    # A pull under way, its continuation pending, finishes first: one started
    # beside it would take the feed again from the start. One within the last
    # minute stands. What asked for this one - a gap, an event naming what is
    # not held - may need what they read before it, so it runs after them.
    pending = fill_pending(feed_id, "schedule_schema")
    throttle = development("resync/throttle", RESYNC_THROTTLE)
    if pending or (row["synced"] and now - row["synced"] < throttle):
        if defer:
            resync_defer(feed_id, throttle + 1 if pending else throttle + 1 - (now - row["synced"]))
        return False
    mochi.db.execute("update feeds set synced=? where id=?", now, feed_id)
    peer = mochi.remote.peer(row["server"])
    schema = schema_fetch(feed_id, peer, SCHEMA_START, name)
    if not schema_arrived(schema):
        return False
    if not insert_feed_schema(feed_id, schema, peer, now, 0, None, pull_subscribed(feed_id)):
        return False
    schema_completed(feed_id)
    return True

# resync_defer(feed_id, wait) puts off a resync request_resync could not start
# for wait seconds, once a feed however often it is asked for meanwhile.
def resync_defer(feed_id, wait):
	if not fill_pending(feed_id, "schedule_resync"):
		mochi.schedule.after("schedule_resync", {"feed": feed_id}, wait)

# schedule_resync(e): a resync put off (resync_defer), put off again while a
# pull still runs.
def schedule_resync(e):
	if e.source != "schedule":
		return
	feed_id = e.data.get("feed", "")
	if not mochi.text.valid(feed_id, "entity"):
		return
	request_resync(feed_id)

# fill_waits: the seconds before each pull of a subscription still filling
# (schedule_fill): the first past the 60 in which request_resync lets no second
# pull start, each after four times the last. Past the last, a view of the feed
# starts them again (maybe_fill), so a subscription nobody looks at wakes
# nothing; All feeds starts them again at most once each fill_rest, as it
# views every feed and a feed whose owner is gone never fills.
fill_waits = [61, 244, 976, 3904, 15616]
fill_rest = 86400

# fill_times() -> fill_waits, or the seconds a test sets as "fill/waits".
def fill_times():
	text = development("fill/waits", "")
	waits = json.decode(text, None) if text else None
	if type(waits) == "list" and waits and all([type(wait) == "int" and wait >= 0 for wait in waits]):
		return waits
	return fill_waits

# fill_pending(feed_id, event) -> bool: whether a scheduled event of the
# subscription is pending: a pull (schedule_fill), the continuation of one
# (schedule_schema), or a resync put off (schedule_resync).
def fill_pending(feed_id, event):
	for scheduled in mochi.schedule.list():
		if scheduled.event == event and scheduled.data.get("feed") == feed_id:
			return True
	return False

# fill_schedule(feed_id, attempt, name, delay) schedules a subscription's pull
# after fill_waits[attempt], or after delay when one is given, unless one is
# pending or the waits have run out; the pull that follows waits the next wait
# in turn. name, when given, asks as a subscriber.
def fill_schedule(feed_id, attempt=0, name=None, delay=None):
	waits = fill_times()
	if attempt >= len(waits) or fill_pending(feed_id, "schedule_fill"):
		return
	data = {"feed": feed_id, "attempt": attempt if delay != None else attempt + 1}
	if name:
		data["name"] = name
	mochi.schedule.after("schedule_fill", data, waits[attempt] if delay == None else delay)

# schedule_fill(e): a subscription still filling pulls the schema, and asks
# again later until it is whole. A pull already under way - a continuation, or
# a part retried - is left to finish first (request_resync).
def schedule_fill(e):
	if e.source != "schedule":
		return
	feed_id = e.data.get("feed", "")
	if not mochi.text.valid(feed_id, "entity"):
		return
	attempt = int(number(e.data.get("attempt"), 0))
	name = e.data.get("name")
	if type(name) != "string" or not mochi.text.valid(name, "line"):
		name = None
	row = mochi.db.row("select populated from feeds where id=?", feed_id)
	if not row or row["populated"] != 0:
		return
	request_resync(feed_id, name, False)
	row = mochi.db.row("select populated from feeds where id=?", feed_id)
	if row and row["populated"] == 0:
		fill_schedule(feed_id, attempt, name)

# maybe_fill(a, feed_id, rest): a view of a subscription still filling pulls
# the schema when no pull is waiting; given rest, only when no view with a rest
# started one within it (filled).
def maybe_fill(a, feed_id, rest=0):
	if not a.user:
		return
	row = mochi.db.row("select server, populated from feeds where id=?", feed_id)
	if not row or not row["server"] or row["populated"] != 0 or fill_pending(feed_id, "schedule_fill"):
		return
	now = mochi.time.now()
	if rest and mochi.db.execute("update feeds set filled=? where id=? and filled<=?", now, feed_id, now - rest) == 0:
		return
	fill_schedule(feed_id, 0, a.user.identity.name, 0)

# maybe_resubscribe re-subscribes an idle remote feed (idle_resync_age), for an
# owner that let the subscriber go, and fills the subscription again from the
# feed's schema, as what was missed is past what the broadcast replays; the
# pull asks as a subscriber, which registers them again before it is read.
# touch() stamps the timer so a dead owner is poked once per window.
def maybe_resubscribe(a, feed_id):
	user_id = a.user.identity.id if a.user else None
	if not user_id:
		return
	row = mochi.db.row("select server from feeds where id=?", feed_id)
	if not row or not row["server"]:
		return
	if mochi.time.now() - mochi.broadcast.seen(feed_id) <= idle_resync_age:
		return
	registration_send(row["server"], headers(user_id, feed_id, "subscribe"), {"name": a.user.identity.name})
	mochi.broadcast.touch(feed_id)
	mochi.db.execute("update feeds set populated=0 where id=?", feed_id)
	fill_schedule(feed_id, 0, a.user.identity.name, 0)

# upkeep_wait: the seconds between two upkeeps of All feeds for one user. Its
# first page is fetched again on every change a socket brings, and the upkeep
# reads every feed.
upkeep_wait = 300

# aggregate_upkeep(a, user_id): what opening one feed does for it, done for
# every feed All feeds lists, at most once each upkeep_wait: each subscription
# gone quiet is taken up with its owner again and each one still filling is
# filled, and each owned feed's memory for today is made.
def aggregate_upkeep(a, user_id):
	now = mochi.time.now()
	if mochi.db.execute("update settings set upkeep=? where id=1 and upkeep<=?", now, now - upkeep_wait) == 0:
		return
	for row in mochi.db.rows("select id from feeds where server!='' and id in (select feed from subscribers where id=?)", user_id) or []:
		maybe_resubscribe(a, row["id"])
		maybe_fill(a, row["id"], fill_rest)
	memories_check_owned()

# websocket_key is the key every feed's frames also reach, so a page or drawer
# following all of a user's feeds holds one socket rather than one per feed:
# core caps a user's sockets, across all their apps and devices, at 32.
websocket_key = "feeds"

# websocket_write sends a frame about one feed to the page following that feed,
# keyed on the fingerprint it connects with, and to anything following them all.
# On the shared key the frame goes wrapped, naming its feed: core also hands
# every websocket write to the user's Mastodon streaming clients, which would
# otherwise be sent each post event twice.
def websocket_write(fingerprint, data):
    mochi.websocket.write(fingerprint, data)
    mochi.websocket.write(websocket_key, {"type": "feeds/frame", "feed": data.get("feed", ""), "frame": data})

# Helper: notify feed subscribers over WebSocket, keyed on the fingerprint the
# frontend connects with.
def broadcast_websocket(feed_id, data):
    if not feed_id:
        return

    fingerprint = mochi.entity.fingerprint(feed_id)
    if not fingerprint:
        return

    websocket_write(fingerprint, data)

def on_db_commit(table, kind, row_uid):
    if not row_uid:
        # Empty when core could not extract a uid from the op's SQL (compound
        # where clauses); no uid, no feed channel. Hard deletes never reach here
        # - the row is gone - so post/delete and tag/remove emit from their
        # handlers.
        return

    msg = None
    feed_id = None

    if table == "posts" and kind in ("insert", "update"):
        row = mochi.db.row("select feed, author from posts where id=?", row_uid)
        if not row:
            return
        feed_id = row["feed"]
        msg_type = "post/create" if kind == "insert" else "post/edit"
        msg = {"type": msg_type, "feed": feed_id, "post": row_uid, "sender": row.get("author", "")}

    elif table == "comments" and kind in ("insert", "update"):
        row = mochi.db.row("select feed, post, subscriber from comments where id=?", row_uid)
        if not row:
            return
        feed_id = row["feed"]
        msg_type = "comment/create" if kind == "insert" else "comment/edit"
        msg = {"type": msg_type, "feed": feed_id, "post": row["post"], "comment": row_uid, "sender": row.get("subscriber", "")}

    elif table == "tags" and kind == "insert":
        tag = mochi.db.row("select object, label, source from tags where id=?", row_uid)
        if not tag:
            return
        post = mochi.db.row("select feed from posts where id=?", tag["object"])
        if not post:
            return
        feed_id = post["feed"]
        msg = {
            "type": "tag/add",
            "feed": feed_id,
            "post": tag["object"],
            "tag": {"id": row_uid, "label": tag["label"], "source": tag["source"]},
        }

    if not msg or not feed_id:
        return

    fingerprint = mochi.entity.fingerprint(feed_id)
    if fingerprint:
        websocket_write(fingerprint, msg)
    if table in ("posts", "comments"):
        websub_announce(feed_id, table)


def feed_by_id(user_id, feed_id):
	feed_data = feed_find(feed_id)
	if not feed_data:
		return None

	if user_id != None:
		feed_data["entity"] = mochi.entity.get(feed_data.get("id"))

	return feed_data

# Helper: Get attachments for a post, falling back to source post attachments for aggregated copies
def post_attachments(post_id, entity_id):
	atts = attachment_list(post_id, entity_id)
	if atts:
		return atts
	# Check if this is a copy from a Mochi feed source (guid is a valid post ID, not an RSS URL)
	sp = mochi.db.row("select guid from source_posts where post=?", post_id)
	if sp and mochi.text.valid(sp["guid"], "id"):
		return attachment_list(sp["guid"], entity_id)
	return []

# Helper: Resolve a feed ID (which might be a fingerprint) to an entity ID
# Returns the entity ID if found, otherwise returns the original input
def resolve_feed_id(feed_id):
	if not feed_id:
		return None

	# If it's already a valid entity ID, return it
	if mochi.text.valid(feed_id, "entity"):
		return feed_id

	# If it's a fingerprint, look up in feeds table
	if mochi.text.valid(feed_id, "fingerprint"):
		row = mochi.db.row("select id from feeds where fingerprint=?", feed_id)
		if row:
			return row["id"]

	return feed_id

# comment_anchor reduces a caller's attachment reference to one this post holds,
# else "". Ids from another post or feed are refused, on HTTP actions and P2P
# events alike.
def comment_anchor(post_id, feed_id, value):
	if type(value) != "string" or not value:
		return ""
	if not attachment_identifier(value):
		return ""
	for att in attachment_list(post_id, feed_id):
		if att["id"] == value:
			return value
	return ""

# feed_comments builds the whole comment tree for one post. It fetches every
# comment for the post in a single query and assembles the tree in memory,
# batching attachments, anchor lookups and reactions across the whole set. It
# used to recurse a level at a time, issuing ~6 queries per comment; a busy
# thread cost hundreds of round trips per post, and action_view calls it per
# post on the page. Answers the root's children.
def feed_comments(user_id, post_data):
	parent_id = ""

	# With the ids each comment's writer picked, so an edit sends them on
	# beside those it picks (the reader holds these rows; event_view does not
	# send them to a viewer elsewhere).
	# And whether the reader's own comment is kept from a send the feed's
	# owner did not answer (pending), for the reader's page to offer to send
	# it again.
	all_comments = mochi.db.rows("select " + COMMENT_COLUMNS + ", mentions, pending from comments where post=? order by created desc", post_data["id"])
	if not all_comments:
		return []

	comment_ids = [c["id"] for c in all_comments]
	places = ", ".join(["?" for _ in comment_ids])

	# Attachments on the comments themselves - one query, grouped by comment id.
	attachments_by_comment = attachment_list_many(comment_ids, post_data["feed"], kind="comment")

	# The post attachment a comment is anchored to - one query for the whole set.
	# Both the display name and the caption come from this single row (was two
	# attachment_get calls per comment for the same attachment).
	anchors = attachment_get_many([c.get("attachment", "") for c in all_comments])

	# Reactions on the comments - one query, grouped by comment id. A removed
	# reaction is a deleted row, so reaction!='' captures every live reaction.
	reactions_by_comment = {}
	for row in mochi.db.rows("select " + REACTION_COLUMNS + " from reactions where comment in (" + places + ") and reaction!=''", *comment_ids) or []:
		reactions_by_comment.setdefault(row["comment"], []).append(row)

	children_by_parent = {}
	for c in all_comments:
		c["feed_fingerprint"] = mochi.entity.fingerprint(c["feed"])
		if c.get("format", "text") == "markdown":
			c["body_markdown"] = mochi.text.markdown(c["body"])
		c["user"] = user_id or ""
		c["attachments"] = attachments_by_comment.get(c["id"], [])
		c["pending"] = bool(c.get("pending")) and bool(user_id) and c["subscriber"] == user_id

		anchor = c.get("attachment", "")
		att = anchors.get(anchor) if anchor else None
		if att:
			c["attachment_name"] = att.get("caption") or att.get("name", "")
			c["attachment_caption"] = att.get("caption", "")
		else:
			c["attachment_name"] = ""
			c["attachment_caption"] = ""

		reactions = reactions_by_comment.get(c["id"], [])
		if user_id:
			mine = ""
			others = []
			for r in reactions:
				if r["subscriber"] == user_id:
					mine = r["reaction"]
				else:
					others.append(r)
			c["my_reaction"] = mine
			c["reactions"] = others
		else:
			c["my_reaction"] = ""
			c["reactions"] = reactions

		# Guard against a self-parented row so the tree cannot become cyclic.
		if c["parent"] != c["id"]:
			children_by_parent.setdefault(c["parent"], []).append(c)

	# order by created desc above preserves each sibling group's original order.
	for c in all_comments:
		c["children"] = children_by_parent.get(c["id"], [])

	return children_by_parent.get(parent_id, [])

def is_reaction_valid(reaction):
	# "none" or empty means remove reaction
	if not reaction or reaction == "none":
		return {"valid": True, "reaction": ""}
	if mochi.text.valid(reaction, "^(like|dislike|laugh|amazed|love|sad|angry|agree|disagree)$"):
		return {"valid": True, "reaction": reaction}
	return {"valid": False, "reaction": ""}

def feed_update(feed_data):
	feed_id = feed_data["id"]
	# Use atomic subquery to avoid race condition
	mochi.db.execute("update feeds set subscribers=(select count(*) from subscribers where feed=?), updated=? where id=?", feed_id, mochi.time.now(), feed_id)
	# The count is not sent to the subscribers: one sign-up then cost one event
	# per subscriber, quadratic in a number anyone can grow, and no page shows
	# a subscriber the count.

# Does the current user own this feed entity?
# Source of truth is core/users.db.entities — the private key bearer is the owner.
def owned(feed_id):
	return len(mochi.entity.get(feed_id)) > 0

# Produce a share link for a feed the caller owns: mochi://<server-peer>/<feed>.
# The peer is this server's libp2p id, so a recipient can subscribe to a PRIVATE
# feed (not directory-listed) by pasting the link - the peer bootstraps first
# contact, after which the learned directory sustains delivery (#209).
def action_share(a): # feeds_share
	if not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return
	feed_id = a.input("feed")
	if not mochi.text.valid(feed_id, "entity"):
		a.error.label(400, "errors.invalid_id")
		return
	if not owned(feed_id):  # gated on a.user above - safe from the anonymous-owner trap
		a.error.label(403, "errors.access_denied")
		return
	peer = mochi.server.id()
	return {"data": {"link": "mochi://" + peer + "/" + feed_id, "peer": peer, "feed": feed_id}}

# Build a set of feed IDs the current user owns, for batched checks in list views.
def owned_set():
	return {e["id"]: True for e in mochi.entity.owned() if e.get("class") == "feed"}

# Readers json.decode a post's `data` everywhere and Starlark has no try/except,
# so a remote owner's unparseable value would abort every handler touching the
# post. Store the re-encoded parse, or nothing.
# clean_post_data plus the rss.link sanitising the create and edit paths do.
# Used where the data comes straight from a peer's schema dump: re-encoding
# alone leaves an unsafe link scheme intact, and it executes on click.
def safe_post_data(value):
	decoded = value
	if type(decoded) == "string":
		decoded = json.decode(decoded, None) if decoded else None
	if type(decoded) != "dict":
		return ""
	return json.encode(sanitize_post_data(decoded))


# post_data_read(value) -> a stored post's data as a dict, its rss a dict or
# absent. New data is cleaned on the way in (sanitize_post_data), but a row
# stored before rss was may hold another shape, which a reader's .get would
# abort on.
def post_data_read(value):
	data = json.decode(value, None) if type(value) == "string" and value else None
	if type(data) != "dict":
		return {}
	if "rss" in data and type(data["rss"]) != "dict":
		data.pop("rss")
	return data

def clean_post_data(value):
	if type(value) == "dict":
		return json.encode(value)
	if type(value) != "string" or not value:
		return ""
	decoded = json.decode(value, None)
	if type(decoded) != "dict":
		return ""
	return json.encode(decoded)

# Columns of `feeds` any viewer may see; the rest is owner configuration. A
# whitelist so a column added later is private by default.
FEED_FIELDS_PUBLIC = ["id", "name", "privacy", "subscribers", "updated", "fingerprint", "banner", "sort", "populated"]
FEED_FIELDS_OWNER = ["server", "read", "ai_mode", "ai_account", "ai_prompt_new", "ai_prompt_rank", "synced"]

# Columns of `posts` any viewer may see. read is the storage account's own
# state - when its user read the post - so it goes only to that user; an
# anonymous request runs on the owner's storage, where it is the owner's
# reading history. A whitelist so a column added later is private by default.
POST_FIELDS_PUBLIC = ["id", "feed", "body", "data", "format", "created", "updated", "edited", "up", "down", "boosts", "mmdd", "author", "novelty", "credibility", "story", "visibility", "warning", "sensitive", "pinned", "language", "remote"]
POST_FIELDS_READER = ["read"]
# The owner's ranking internals: kept here for the sorts, never sent to a
# viewer on another server (event_view).
POST_FIELDS_RANKING = ["mmdd", "novelty", "credibility", "story"]

# The columns of a comment and of a reaction any viewer is sent. A comment's
# account is the owner's hosted account it arrived through, which is the
# owner's own. Whitelists, so a column added later is private by default.
COMMENT_COLUMNS = "id, feed, post, parent, subscriber, name, body, format, created, edited, attachment, remote, page"
REACTION_COLUMNS = "feed, post, comment, subscriber, name, reaction"

# Project a post row down to what the caller is entitled to see: reader when
# the caller is the storage account's user; remote when the caller is a viewer
# on another server, who is not sent the owner's ranking internals. The
# relevance sorts' computed effective_score rides along until action_view drops
# it.
def post_projected(post, reader, remote=False):
	out = {}
	for field in POST_FIELDS_PUBLIC + ["effective_score"]:
		if field in post and not (remote and field in POST_FIELDS_RANKING):
			out[field] = post[field]
	if reader:
		for field in POST_FIELDS_READER:
			if field in post:
				out[field] = post[field]
	return out

# Project a feed row down to what the caller is entitled to see.
def feed_visible(feed, is_owner):
	if feed == None:
		return None
	out = {}
	for field in FEED_FIELDS_PUBLIC:
		if field in feed:
			out[field] = feed[field]
	if is_owner:
		for field in FEED_FIELDS_OWNER:
			if field in feed:
				out[field] = feed[field]
		if feed.get("id"):
			out["publish"] = publish_list(feed["id"])
	return out

def is_feed_owner(user_id, feed_data):
	if feed_data == None or not user_id:
		return False
	feed_id = feed_data.get("id")
	if not feed_id:
		return False
	return owned(feed_id)

# Helper: Check if user is subscribed to a feed
def is_user_subscribed(user_id, feed_entity_id):
	if not user_id or not feed_entity_id:
		return False
	return mochi.db.exists("select 1 from subscribers where feed=? and id=?", feed_entity_id, user_id)

def get_user_feeds(user_id):
	owned_ids = owned_set()
	all_local = mochi.db.rows("select * from feeds order by updated desc")
	owned_feeds = [f for f in all_local if owned_ids.get(f["id"])]
	subscribed_feeds = mochi.db.rows("""
		select f.* from feeds f
		inner join subscribers s on f.id = s.feed
		where s.id = ?
		order by f.updated desc
	""", user_id)
	seen_feed_ids = set()
	user_feeds = []
	for feed in owned_feeds:
		feed["fingerprint"] = mochi.entity.fingerprint(feed["id"])
		feed["isSubscribed"] = False
		feed["owner"] = 1
		user_feeds.append(feed)
		seen_feed_ids.add(feed["id"])
	for feed in subscribed_feeds:
		if feed["id"] not in seen_feed_ids:
			feed["fingerprint"] = mochi.entity.fingerprint(feed["id"])
			feed["isSubscribed"] = True
			feed["owner"] = 0
			user_feeds.append(feed)
			seen_feed_ids.add(feed["id"])
	# Add unread counts
	for feed in user_feeds:
		feed_read = feed.get("read", 0)
		row = mochi.db.row("select count(*) as n from posts where feed=? and read=0 and created>?", feed["id"], feed_read)
		feed["unread"] = row["n"] if row else 0
	return sorted(user_feeds, key=lambda f: -f.get("updated", 0))

def set_feed_updated(feed_id, ts = -1):
	if ts == -1:
		ts = mochi.time.now()
	mochi.db.execute("update feeds set updated=? where id=?", ts, feed_id)
	
def set_post_updated(post_id, ts = -1):
	if ts == -1:
		ts = mochi.time.now()
	mochi.db.execute("update posts set updated=? where id=?", ts, post_id)

def get_feed_subscriber(feed_data, subscriber_id):
	sub_data = mochi.db.row("select * from subscribers where feed=? and id=?", feed_data["id"], subscriber_id)
	if not sub_data or len(sub_data) == 0:
		return None
	return sub_data

def post_reaction_set(post_data, subscriber_id, name, reaction):
	if reaction:
		mochi.db.execute("replace into reactions ( feed, post, subscriber, name, reaction ) values ( ?, ?, ?, ?, ? )", post_data["feed"], post_data["id"], subscriber_id, name, reaction)
	else:
		mochi.db.execute("delete from reactions where feed=? and post=? and comment='' and subscriber=?", post_data["feed"], post_data["id"], subscriber_id)
	
	# Update cached scores for ranking
	update_post_scores(post_data["id"])

	set_post_updated(post_data["id"])
	set_feed_updated(post_data["feed"])

# Helper: Update cached scores in posts table based on reactions
# A reaction counts for a post (up) or against it (down), in its score and in
# the interests of the user who reacts.
REACTIONS_UP = ["like", "love", "laugh", "amazed", "agree"]
REACTIONS_DOWN = ["dislike", "sad", "angry", "disagree"]

# The emoji each reaction shows as, as the web client's reaction picker has
# them, for a notification that names a reaction.
REACTION_EMOJI = {"like": "👍", "dislike": "👎", "laugh": "😂", "amazed": "😮", "love": "😍", "sad": "😢", "angry": "😡", "agree": "🤝", "disagree": "🙅"}

def update_post_scores(post_id):
	# Map reactions to up/down
	reactions = mochi.db.rows("select reaction from reactions where post=? and comment=''", post_id)
	up = 0
	down = 0
	for r in reactions:
		reaction = r["reaction"]
		if reaction in REACTIONS_UP:
			up += 1
		elif reaction in REACTIONS_DOWN:
			down += 1
	mochi.db.execute("update posts set up=?, down=? where id=?", up, down, post_id)

VALID_SORTS = ["", "new", "hot", "top", "interests", "ai", "relevant"]

# Helper: Get post sort order based on sort type
# Every order ends on the id, so posts sharing a second keep one order from
# page to page. now is the moment a scored list began.
def get_post_order(sort, prefix="", now=None):
	if now == None:
		now = mochi.time.now()
	last = prefix + "created desc, " + prefix + "id desc"
	if sort == "top":
		return "(" + prefix + "up - " + prefix + "down) desc, " + last
	if sort == "hot":
		# score / (age_in_hours + 2)
		# Use max(..., 1) to prevent divide by zero if created time is in the future due to clock skew
		return "((" + prefix + "up - " + prefix + "down) + 1) / max(((" + str(now) + " - " + prefix + "created) / 3600) + 2, 1) desc, " + last
	# Default is "new" (also used as fallback for ai/interests/relevant which do post-query sorting)
	return last

# A list of posts in a time order resumes after the last post it showed, by its
# time and id, since many posts share a second; resuming at the second alone
# skipped the rest of it. A scored order resumes at a position, its scores and
# unread set reckoned as they stood when the list began: the last post's time
# is no place in a list sorted by score. The relevance sorts resume the same
# way (page_positioned): paged by a bare offset, an Unread list lost a page of
# unread posts for every page read, as each was marked read while it was
# scrolled through and the next offset stepped over that many more.
def page_scored(sort):
	return sort in ("top", "hot")

# page_positioned(sort, relevance) -> whether a list resumes at a position
# rather than after its last post: a scored order, and a relevance sort, which
# only a signed-in reader gets.
def page_positioned(sort, relevance):
	return page_scored(sort) or bool(relevance)

# page_cursor(cursor, before, scored) -> where a list of posts resumes: None for
# its first page, {created, id} for a time order or {position, started} for a
# scored one, or False for a cursor of another shape. A client that predates
# the cursor sends the page's nextCursor as before: a time, or for a scored
# order a position.
def page_cursor(cursor, before, scored):
	if cursor:
		first, _, second = str(cursor).partition(":")
		if not mochi.text.valid(first, "integer"):
			return False
		if scored:
			if not mochi.text.valid(second, "integer"):
				return False
			return {"position": max(int(first), 0), "started": int(second)}
		if not mochi.text.valid(second, "constant"):
			return False
		return {"created": int(first), "id": second}
	if not before or not mochi.text.valid(str(before), "integer"):
		return None
	if scored:
		return {"position": max(int(before), 0), "started": 0}
	return {"created": int(before), "id": ""}

# page_where(cursor, prefix) -> the condition and its arguments that resume a
# newest-first list after the post its cursor names. The bound on created alone
# keeps the walk on the created index: written as one "or", it read every row
# past the cursor (37 ms against 0.07 ms at 200,000 posts). A list resumed at a
# position keeps to the posts it began with, created no later than the moment
# it began: one arriving between its pages would shift every position after
# it, showing a post twice or skipping one.
def page_where(cursor, prefix=""):
	if cursor and "position" in cursor:
		if cursor["started"] > 0:
			return " and " + prefix + "created<=?", [cursor["started"]]
		return "", []
	if not cursor or "created" not in cursor:
		return "", []
	if cursor["id"]:
		return " and " + prefix + "created<=? and (" + prefix + "created<? or " + prefix + "id<?)", [cursor["created"], cursor["created"], cursor["id"]]
	return " and " + prefix + "created<?", [cursor["created"]]

# page_next(posts, scored, position, started, limit) -> the nextCursor and
# cursor of the page after this one.
def page_next(posts, scored, position, started, limit):
	if scored:
		after = position + limit
		return after, str(after) + ":" + str(started)
	last = posts[-1]
	return last["created"], str(last["created"]) + ":" + last["id"]

def comment_reaction_set(comment_data, subscriber_id, name, reaction):
	if reaction:
		mochi.db.execute("replace into reactions ( feed, post, comment, subscriber, name, reaction ) values ( ?, ?, ?, ?, ?, ? )", comment_data["feed"], comment_data["post"], comment_data["id"], subscriber_id, name, reaction)
	else:
		mochi.db.execute("delete from reactions where feed=? and post=? and comment=? and subscriber=?", comment_data["feed"], comment_data["post"], comment_data["id"], subscriber_id)
	set_post_updated(comment_data["post"])
	set_feed_updated(comment_data["feed"])

def headers(from_id, to_id, event):
	return {"from": from_id, "to": to_id, "service": "feeds", "event": event}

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

# Validate and clean a tag label
# validate_tag(label) -> string: a label a user or a feed's import may give a
# post, cleaned: up to 50 letters and digits of any script, spaces, hyphens and
# slashes. Read by code point; elems() yields bytes, and a byte of a letter
# outside ASCII is no letter.
def validate_tag(label):
	if not label:
		return None
	label = label.strip().lower()
	if not label or len(list(label.codepoints())) > 50:
		return None
	for ch in label.codepoints():
		if not (ch.isalpha() or ch.isdigit() or ch == " " or ch == "-" or ch == "/"):
			return None
	return label

# filter_tag(label) -> string: a label posts are filtered by, cleaned as the
# labels posts carry are kept. A post's AI tags are any label the model names
# ("u.s. senate"), so the filter takes any label, not only one a user may give.
def filter_tag(label):
	if type(label) != "string":
		return None
	label = label.strip().lower()
	if not label or len(label) > 200:
		return None
	return label


# Extract http(s) URLs from free text (brackets, parens and quotes treated as
# delimiters so markdown and HTML links are picked up)
def extract_urls(text):
	if not text:
		return []
	cleaned = text
	for ch in ["\n", "\t", "(", ")", "<", ">", '"', "'", "[", "]", ","]:
		cleaned = cleaned.replace(ch, " ")
	urls = []
	for token in cleaned.split(" "):
		if token.startswith("http://") or token.startswith("https://"):
			urls.append(token)
	return urls

# Reduce a URL to its host (scheme, path, credentials, port and leading www.
# stripped), lowercased
def url_domain(url):
	if not url:
		return ""
	if "://" in url:
		url = url[url.index("://") + 3:]
	for sep in ["/", "?", "#"]:
		if sep in url:
			url = url[:url.index(sep)]
	if "@" in url:
		url = url[url.index("@") + 1:]
	if ":" in url:
		url = url[:url.index(":")]
	if url.startswith("www."):
		url = url[4:]
	return url.lower()

# Collect unique domains from a list of URLs, preserving order
def collect_domains(urls):
	domains = []
	seen = {}
	for url in urls:
		domain = url_domain(url)
		if domain and domain not in seen:
			seen[domain] = True
			domains.append(domain)
	return domains

# Default AI prompts
AI_PROMPT_NEW = "Extract the key entities and topics (up to 10) from this post, with canonical English names and relevance scores (0-100). Prefer well-known entities and broad topics that would have their own Wikipedia article (e.g. 'technology', 'sport', 'football') over compound phrases or niche terms. Prefer singular forms. Include specific names only when they are the central subject.\n\nIf a post is an advertisement, deal, sponsored content, product promotion, shopping guide, or deals roundup (e.g. 'best deals', 'on sale now', 'save $X'), include 'advertising' as an entity with high relevance.\n\nIf the title uses clickbait patterns, include 'clickbait' as an entity with high relevance. Patterns: vague demonstratives ('this', 'these'), withholding ('you won\\'t believe', 'what happened next', 'not what you think'), emotional bait ('will blow your mind', 'will shock you', 'changed my life'), affiliate language ('you need to know', 'we tested', 'we found').\n\nEach post may be prefixed in brackets with its source publication and any linked domains. When the source, or a linked domain, corresponds to a well-known company, publication, or institution, include it as an entity with moderate relevance (around 40-60). Do not create a tag from a generic, unrecognised, or link-shortener domain.\n\nIf a post should be dropped entirely (e.g. it is empty, a cookie notice, a paywall message, or pure spam with no editorial content), set \"drop\": true.\n\nReturn JSON only:\n[{\"index\": 0, \"drop\": false, \"entities\": [{\"name\": \"Germany\", \"relevance\": 90}]}]\n\nPosts:\n{{posts}}"
AI_PROMPT_STORY = "A feed has received a new post. Decide whether it reports exactly the same news as one of the earlier posts listed below.\n\nTwo posts report the same news only when both report the same single event, announcement, release or decision. They are different stories when they only share a topic, subject, person, organisation, place or product; when one reports a reaction to, consequence of or follow-up to the other; when they cover different days or stages of something ongoing, such as a trial, war, campaign or investigation; or when one is an opinion piece, review, guide or roundup and the other a news report. If you are not certain, answer null: a missed match only shows the reader a second post, but a wrong match hides a different story from them.\n\nIf it is the same news, also decide whether the new post is a better account of it than that earlier post: more complete, clearer and more informative, from a source at least as credible. Each post shows its source, the source's credibility rating (0-100) and when it was published.\n\nNew post:\n{{post}}\n\nEarlier posts:\n{{posts}}\n\nReturn JSON only:\n{\"story\": <number or null>, \"event\": \"<the event>\", \"better\": <true or false>}\n\n\"story\" is the number of the earlier post that reports the same news, or null if none does. \"event\" names, in a few words, the single event both posts report, and is empty when \"story\" is null. \"better\" is true only if the new post is the better account."
AI_PROMPT_RANK = "Given a user's interests and a list of posts, score each post 0-100 based on relevance to the user.\nEach post has a credibility rating (0-100). Apply credibility linearly: a post with credibility 70 should have its score multiplied by 70%, credibility 50 by 50%. A post with credibility 100 is unaffected.\n\nUser interests: {{interests}}\n\nPosts:\n{{posts}}\n\nReturn JSON only, one score per post in order:\n[{\"index\": 0, \"score\": 85}, ...]"
AI_PROMPT_CREDIBILITY = "Rate the factual credibility of this news source on a scale of 0 to 100.\nSource: {{source}}\nDomain: {{domain}}\nGuidelines:\n- 85-100: Wire services, major quality broadsheets\n- 60-84: Established outlets with good editorial standards\n- 40-59: Mixed record, some editorial concerns\n- 20-39: Frequent accuracy issues or strong ideological slant\n- 0-19: Known misinformation or propaganda sources\nIf you do not recognise the source, respond with 60.\nRespond with only the integer score, nothing else."

AI_PROMPT_DEFAULTS = {
	"new": AI_PROMPT_NEW,
	"rank": AI_PROMPT_RANK,
	"credibility": AI_PROMPT_CREDIBILITY,
}

# Get custom AI prompt for a feed entity, or return default
def get_ai_prompt(feed_id, prompt_type):
	col = "ai_prompt_" + prompt_type
	row = mochi.db.row("select " + col + " from feeds where id=?", feed_id)
	if row and row.get(col, ""):
		return row[col]
	return AI_PROMPT_DEFAULTS.get(prompt_type, "")

# Get custom AI prompt from user preferences, or return default
def get_user_ai_prompt(a, prompt_type):
	custom = a.user.preference.get("ai_prompt_" + prompt_type)
	if custom:
		return custom
	return AI_PROMPT_DEFAULTS.get(prompt_type, "")

# Resolve AI account: 0 means use default AI account
def resolve_ai_account(ai_account):
	# Account ids are strings now; the stored value may be the legacy integer read
	# back from the integer-affinity column (0 = none), so normalise to a string id.
	ai_account = str(ai_account) if ai_account else ""
	if ai_account:
		return ai_account
	accounts = mochi.account.list("ai")
	if not accounts:
		return ""
	for acc in accounts:
		if "ai" in acc.get("default", "").split(","):
			return acc["id"]
	return accounts[0]["id"]

# A post as an AI prompt sees it: the title once, then up to `limit` characters
# of the rest. An RSS post's body begins with its own title, so prefixing the
# title as well spent the limit on a second copy of it.
def post_prompt(post, limit):
	data = json.decode(post.get("data", "") or "{}", None)
	if type(data) != "dict":
		data = {}
	rss = data.get("rss", {})
	if type(rss) != "dict":
		rss = {}
	title = (data.get("title", "") or rss.get("title", "") or "").strip()
	body = (post.get("body", "") or "").strip()
	if title and body.startswith(title):
		body = body[len(title):]
	body = " ".join(body.split())
	if len(body) > limit:
		body = body[:limit]
	if title and body:
		return title + ": " + body
	return title or body

# Transform a post using AI before ingestion
# Returns (action, fields) where action is "continue" or "drop"
def transform_post(transform, feed_id, fields):
	if not transform:
		return ("continue", fields)
	feed_row = mochi.db.row("select ai_account from feeds where id=?", feed_id)
	if not feed_row:
		return ("continue", fields)
	account = resolve_ai_account(feed_row.get("ai_account", 0))
	if not account:
		return ("continue", fields)
	# The image_text note is descriptive, not an instruction: the owner's own
	# instruction still decides what happens. Without it the field arrives
	# unexplained and an instruction that says "use the image's caption" has no
	# way to know where to look.
	prompt = "You are processing a post from a feed source. Apply the source owner's instruction to the post.\n\n<post>\n" + json.encode(fields) + "\n</post>\n\nA post may carry an \"image_text\" field. That is the alt or title text of the post's only image, present when the post has no description of its own - a web comic's caption, for instance.\n\n<instruction>\n" + transform + "\n</instruction>\n\nRespond with a JSON object with these fields:\n- \"action\": \"continue\" to include this post, or \"drop\" to exclude it\n- \"post\": the modified post fields (same keys as the input, required when action is \"continue\")\n\nReturn ONLY a valid JSON object."
	result = mochi.ai.prompt(prompt, account=account)
	if result["status"] != 200 or not result.get("text", ""):
		return ("continue", fields)
	text = result["text"].strip()
	if text.startswith("```"):
		first_newline = text.index("\n") if "\n" in text else 3
		text = text[first_newline + 1:]
		if text.endswith("```"):
			text = text[:-3].strip()
	while text.startswith("`"):
		text = text[1:]
	while text.endswith("`"):
		text = text[:-1]
	text = text.strip()
	if not text.startswith("{"):
		return ("continue", fields)
	parsed = json.decode(text, None)
	if not parsed:
		return ("continue", fields)
	action = parsed.get("action", "continue")
	if action == "drop":
		return ("drop", fields)
	# Only the fields the post had, and only as text: every caller joins and
	# stores them as strings, and the model's output is steered by the source's
	# own text, so a number, list or object there would abort the poll on every
	# run. A field left out or given another type stays as it was.
	post_fields = parsed.get("post")
	if type(post_fields) == "dict" and post_fields:
		merged = dict(fields)
		for k in fields:
			if type(post_fields.get(k)) == "string":
				merged[k] = post_fields[k]
		return ("continue", merged)
	return ("continue", fields)

# Tag a post using AI, storing results as AI tags
def ai_tag_post(feed_id, post_id):
	feed_data = mochi.db.row("select * from feeds where id=?", feed_id)
	if not feed_data or feed_data.get("ai_mode", "") == "":
		return
	account = resolve_ai_account(feed_data.get("ai_account", 0))
	if not account:
		return
	post = mochi.db.row("select id, body, data from posts where id=?", post_id)
	if not post:
		return
	if len(post["body"]) < 20:
		return
	image = ""
	if post.get("data"):
		data = post_data_read(post["data"])
		image = data.get("rss", {}).get("image", "")
	reading = post_reading(post)
	prompt = get_ai_prompt(feed_id, "new").replace("{{posts}}", "0. " + reading)
	result = mochi.ai.prompt(prompt, account=account)
	if result["status"] != 200:
		mochi.log.debug("ai_tag_post: AI call failed post=" + post_id + " status=" + str(result["status"]) + " text=" + str(result.get("text", ""))[:500])
		return
	items = parse_unified_tag_response(result["text"])
	if not items:
		mochi.log.debug("ai_tag_post: AI response unparseable post=" + post_id + " raw=" + str(result.get("text", ""))[:500])
		return
	entry = items[0] if items else None
	if not entry:
		return
	# The AI drop rule filters RSS residue (ads, cookie notices, paywalls). Never
	# drop a directly-authored post, an image post (the prompt cannot see its
	# substance), or a transformed source's post (its drop decision was applied at
	# ingestion). Keep the source_posts row so the guid stays seen.
	if entry.get("drop"):
		source = mochi.db.row("select s.transform from sources s join source_posts sp on sp.source=s.id where sp.post=?", post_id)
		if not source:
			mochi.log.info("ai_tag_post: ignoring AI drop for directly-authored post %s", post_id)
		elif image:
			mochi.log.info("ai_tag_post: ignoring AI drop for image post %s", post_id)
		elif source["transform"]:
			mochi.log.info("ai_tag_post: ignoring AI drop for transformed source post %s", post_id)
		else:
			mochi.log.info("ai_tag_post: AI dropped source post %s", post_id)
			mochi.db.execute("delete from posts where id=?", post_id)
			mochi.db.execute("delete from follows where post=?", post_id)
			return "drop"

	entities = entry.get("entities", [])
	if not entities:
		return
	return ai_tag_entities(feed_id, post_id, entities, 0, mochi.crypto.hash.sha256(reading))[1] or None

# post_reading is what the AI reads of a post to tag it: its text, after the
# publication it came from and the domains it links to, so the AI can tag
# recognisable publishers (resolved via QID; unrecognised domains drop out).
def post_reading(post):
	source_name = ""
	link = ""
	if post.get("data"):
		data = post_data_read(post["data"])
		rss = data.get("rss", {})
		source_name = rss.get("source", "")
		link = rss.get("link", "")
	domains = collect_domains(([link] if link else []) + extract_urls(post["body"]))
	context = []
	if source_name:
		context.append("source: " + source_name)
	if domains:
		context.append("links: " + ", ".join(domains))
	prefix = ("[" + " | ".join(context) + "] ") if context else ""
	return prefix + post_prompt(post, 500)

# post_current reports whether a post still reads as it did to its tagging
# pass (digest, of its post_reading). Its time of editing is no sign: a poll's
# new counts change it, and two edits within a second share it.
def post_current(post_id, digest):
	post = mochi.db.row("select body, data from posts where id=?", post_id)
	return post != None and mochi.crypto.hash.sha256(post_reading(post)) == digest

# ai_tag_again books a post's tagging pass once more, when its text changed
# while it was tagged, unless one already waits: an edit here books its own,
# and one from elsewhere (a followed person's) does not.
def ai_tag_again(feed_id, post_id):
	for se in mochi.schedule.list():
		if se.event == "schedule_ai_tag" and se.data.get("post") == post_id:
			return
	mochi.schedule.after("schedule_ai_tag", {"feed": feed_id, "post": post_id}, 0)

# ai_tag_entities makes a post's tags of the entities the AI named, each
# resolved to its Wikidata entity, and answers how many it made and "wait"
# if any wait, "stale" if the post's text changed since its pass read it
# (digest), or "". Those Wikidata does not answer for wait for a later step
# (schedule_ai_entities), which does not ask the AI again; since is when
# Wikidata first did not answer for them, or 0.
def ai_tag_entities(feed_id, post_id, entities, since, digest):
	kept = []
	names = []
	found = []
	patient = not since or mochi.time.now() - since < WIKIDATA_PATIENCE
	# Resolve each entity name to a Wikidata QID via search (ignore AI-provided QIDs)
	for item in entities:
		names.append(item["name"])
		results = qid_search(item["name"], "en")
		if results == None and patient:
			# Only this one waits: Wikidata may yet answer for the others.
			kept.append(item)
			continue
		if results:
			found.append((item, results[0]["qid"]))
	# The text changed while its entities were looked up: they are of the text
	# before, so none is kept, and the post is tagged again.
	if not post_current(post_id, digest):
		ai_tag_again(feed_id, post_id)
		return 0, "stale"
	inserted = 0
	qid_dup = 0
	# One batched broadcast for every tag added in this pass, not one per tag.
	tag_updates = []
	for item, qid in found:
		# Skip if this post already has a tag for this QID (different label, same entity)
		if mochi.db.exists("select 1 from tags where object=? and qid=?", post_id, qid):
			qid_dup += 1
			continue
		inserted += 1
		tag_id = mochi.uid()
		label = item["name"].lower()
		mochi.db.execute(
			"insert or ignore into tags (id, object, label, qid, relevance, source) values (?, ?, ?, ?, ?, 'ai')",
			tag_id, post_id, label, qid, item["relevance"]
		)
		tag_updates.append({"id": tag_id, "object": post_id, "label": label, "qid": qid, "relevance": item["relevance"], "source": "ai"})
	if kept:
		ai_entities_keep(feed_id, post_id, kept, since or mochi.time.now(), digest)
	elif inserted == 0 and qid_dup == 0:
		mochi.log.debug("ai_tag_post: no QIDs resolved for any entity post=" + post_id + " names=" + str(names))

	# One batched broadcast per AI tag pass. Subscribers on new
	# versions apply via event_tag_add_batch; older subscribers ignore
	# the event and miss the AI tags until they upgrade.
	if tag_updates:
		broadcast_event(feed_id, "tag/add/batch", {"items": tag_updates})
	return inserted, "wait" if kept else ""

# How many bytes of entities a step waiting on Wikidata carries: a scheduled
# step's data holds at most 4 KB.
AI_ENTITIES_BYTES = 3000

# ai_entities_keep books the step that makes the tags of a post's entities
# Wikidata did not answer for, once it may have recovered. An entity whose
# name is too long to carry is left out. The size is counted as core stores
# the data, which writes each of < > & as six bytes.
def ai_entities_keep(feed_id, post_id, entities, since, digest):
	kept = []
	size = 0
	for item in entities:
		entry = {"name": item["name"], "relevance": item["relevance"]}
		name = item["name"]
		length = len(json.encode(entry)) + 5 * (name.count("<") + name.count(">") + name.count("&")) + 1
		if size + length > AI_ENTITIES_BYTES:
			continue
		size += length
		kept.append(entry)
	if kept:
		mochi.schedule.after("schedule_ai_entities", {"feed": feed_id, "post": post_id, "entities": kept, "since": since, "digest": digest}, wikidata_wait(since))

# ai_entities_cancel drops the steps waiting to make a post's AI tags, when
# its text changes and it is tagged again: they hold what the AI named in the
# text before.
def ai_entities_cancel(post_id):
	for se in mochi.schedule.list():
		if se.event == "schedule_ai_entities" and se.data.get("post") == post_id:
			mochi.schedule.cancel(se.id)

# Scheduled step making the tags of the entities the AI named for a post that
# Wikidata did not answer for, without asking the AI again, and scoring the
# post for its owner again with them.
def schedule_ai_entities(e):
	if e.source != "schedule":
		return
	feed_id = e.data.get("feed", "")
	post_id = e.data.get("post", "")
	entities = e.data.get("entities")
	since = e.data.get("since", 0)
	digest = e.data.get("digest", "")
	# A step's data comes back from JSON, its numbers as floats.
	if not feed_id or not post_id or not listlike(entities) or type(since) not in ("int", "float") or type(digest) != "string":
		return
	if not mochi.db.exists("select 1 from posts where id=? and feed=?", post_id, feed_id):
		return
	valid = [{"name": x["name"], "relevance": int(x["relevance"])} for x in entities
		if type(x) == "dict" and type(x.get("name")) == "string" and x.get("name") and type(x.get("relevance")) in ("int", "float")]
	inserted, outcome = ai_tag_entities(feed_id, post_id, valid, int(since), digest) if valid else (0, "")
	if inserted and e.user:
		score_posts_for_viewer([post_id], e.user.identity.id)
	# The post's story waited for these tags (schedule_ai_tag), but for one
	# step only: one entity Wikidata goes on not answering for does not hold
	# the post out of its story all day. A post is placed once (story_place),
	# so the steps after leave it where it is. One whose text changed is
	# placed by the pass that tags it again.
	if outcome != "stale":
		story_queue(feed_id, post_id)

# Parse the tagging AI response: [{"index": N, "drop": bool, "entities": [{"name": "...", "relevance": N}]}]
def parse_unified_tag_response(text):
	text = text.strip()
	if text.startswith("```"):
		lines = text.split("\n")
		text = "\n".join(lines[1:-1]).strip()
	# Strip any remaining backticks wrapping the JSON
	while text.startswith("`"):
		text = text[1:]
	while text.endswith("`"):
		text = text[:-1]
	text = text.strip()
	if not text.startswith("["):
		return []
	# Handle potentially truncated JSON by finding the last complete entry
	if not text.endswith("]"):
		last_close = text.rfind("}]")
		if last_close < 0:
			return []
		text = text[:last_close + 2]
	items = json.decode(text, None)
	if type(items) != "list" or not items:
		return []
	result = []
	for item in items:
		if type(item) != "dict":
			continue
		idx = item.get("index", 0)
		entities = []
		found = item.get("entities", [])
		if type(found) != "list":
			found = []
		for e in found:
			if type(e) != "dict":
				continue
			name = e.get("name", "")
			relevance = e.get("relevance", 0)
			if not name or type(name) != "string":
				continue
			if type(relevance) not in ("int", "float"):
				continue
			relevance = int(relevance)
			if relevance < 0 or relevance > 100:
				continue
			entity = {"name": name, "relevance": relevance}
			qid = e.get("qid", "")
			if qid and type(qid) == "string":
				entity["qid"] = qid
			entities.append(entity)
		drop = item.get("drop", False) == True
		result.append({"index": idx, "entities": entities[:10], "drop": drop})
	return result

# Scheduled event handler for AI tagging (manual posts, aggregating feed copies, RSS posts)
def schedule_ai_tag(e):
	if e.source != "schedule":
		return
	feed_id = e.data.get("feed", "")
	post_id = e.data.get("post", "")
	if feed_id and post_id:
		outcome = ai_tag_post(feed_id, post_id)
		if outcome == "drop":
			return

		# Broadcast post to subscribers if deferred from RSS ingestion
		if e.data.get("broadcast"):
			post = mochi.db.row("select * from posts where id=?", post_id)
			if post:
				data = json.decode(post["data"], None) or {} if post.get("data") else {}
				post_event = {"id": post_id, "created": post["created"], "body": post["body"], "data": data, "credibility": post.get("credibility", 100)}
				tags = mochi.db.rows("select id, label, qid, relevance, source from tags where object=?", post_id) or []
				if tags:
					post_event["tags"] = [{"id": t["id"], "label": t["label"], "qid": t.get("qid", ""), "relevance": t.get("relevance", 0), "source": t.get("source", "")} for t in tags]
				user_id = e.user.identity.id if e.user else None
				broadcast_event(feed_id, "post/create", post_event, user_id)
				broadcast_websocket(feed_id, {"type": "post/create", "feed": feed_id, "post": post_id})

		# Score post for the owner now that tags are available
		viewer_id = e.user.identity.id if e.user else None
		if viewer_id:
			score_posts_for_viewer([post_id], viewer_id)

		# Place the post in a story now that its tags exist, or, while the
		# AI's entities wait for Wikidata, once the step making their tags
		# has run: a post is placed once, and with no tags it finds no story.
		# One whose text changed while it was tagged is placed by the pass
		# that tags it again.
		if outcome not in ("wait", "stale"):
			story_queue(feed_id, post_id)

# story_queue queues a post of a feed that groups its posts into stories for
# placement. Placement takes one post at a time per feed (see story_drain), so
# it is queued rather than done here.
def story_queue(feed_id, post_id):
	if mochi.db.exists("select 1 from feeds where id=? and ai_mode='tag+deduplicate'", feed_id):
		mochi.db.execute("insert or ignore into placements (post, feed, queued) values (?, ?, ?)", post_id, feed_id, mochi.time.now())
		mochi.schedule.after("schedule_story", {"feed": feed_id}, 0)

# Scheduled event handler for background AI reranking
def schedule_ai_rerank(e):
	if e.source != "schedule":
		return
	feed_id = e.data.get("feed", "")
	if feed_id:
		ai_rerank_batch(feed_id)

# Scheduled event handler for background re-scoring of interest scores.
# Triggered when a user's interests change (detected at view time).

def schedule_scores_refresh(e):
	if e.source != "schedule":
		return
	viewer_id = e.data.get("viewer", "")
	if not viewer_id:
		return
	# Find the latest interest update time
	all_interests = mochi.interests.list()
	max_interest_updated = 0
	for i in all_interests:
		u = i.get("updated", 0)
		if u > max_interest_updated:
			max_interest_updated = u
	if max_interest_updated == 0:
		return

	# Re-score posts with stale scores (computed before the interest change)
	rows = mochi.db.rows(
		"select post as id from post_scores where viewer = ? and computed < ? order by computed asc limit 500",
		viewer_id, max_interest_updated
	) or []
	if rows:
		score_posts_for_viewer([r["id"] for r in rows], viewer_id)

# Near-duplicate posts are grouped into stories. A post that reports nothing
# earlier in the feed starts a story, named by the post's own id; a post that
# reports the same story as an earlier one joins it. Only a story's best post
# keeps full novelty, so the ranking shows one account of each story, and a
# better account arriving later takes over unless the reader has already seen
# the story.

# How far back a new post looks for its story, in seconds.
STORY_WINDOW = 259200

# The most stories one placement shows the AI.
STORY_CANDIDATES = 15

# Novelty of a story's posts other than its best.
STORY_DUPLICATE = 10

# Seconds one placement pass may run before leaving the rest to a follow-up.
STORY_BUDGET = 50

# Output tokens for the story decision: room for a thinking model's reasoning
# before its short answer.
STORY_TOKENS = 4096

# A post's line in the story prompt: its source, the source's credibility and
# when it was published, then its text. The time lets the AI tell a trial's
# second day from its first.
def story_line(post):
	data = json.decode(post.get("data", "") or "{}", None)
	rss = data.get("rss", {}) if type(data) == "dict" else {}
	source = rss.get("source", "") if type(rss) == "dict" else ""
	parts = [source] if source else []
	parts.append("credibility " + str(post.get("credibility", 100)))
	if post.get("published"):
		parts.append("published " + post["published"] + " UTC")
	return "[" + ", ".join(parts) + "] " + post_prompt(post, 500)

# The story prompt for a new post and the best post of each candidate story.
def story_prompt(post, candidates):
	lines = [str(i) + ". " + story_line(c["post"]) for i, c in enumerate(candidates)]
	return AI_PROMPT_STORY.replace("{{post}}", story_line(post)).replace("{{posts}}", "\n".join(lines))

# Read the AI's story decision: the index of the candidate the new post joins,
# or None, and whether the new post is the better account. Anything malformed
# reads as no match, so the post starts a story of its own, and so does a match
# that names no event: the AI has to say what the two posts both report.
def story_parse(text, count):
	none = {"story": None, "better": False}
	text = (text or "").strip()
	start = text.find("{")
	end = text.rfind("}")
	if start < 0 or end < start:
		return none
	answer = json.decode(text[start:end + 1], None)
	if type(answer) != "dict":
		return none
	index = answer.get("story")
	if type(index) == "float" and index == int(index):
		index = int(index)
	if type(index) != "int" or index < 0 or index >= count:
		return none
	event = answer.get("event")
	if type(event) != "string" or not event.strip():
		return none
	return {"story": index, "better": answer.get("better") == True}

# What a decision does: the story the new post belongs to, and the novelty each
# affected post should have. A better account takes over from the story's best
# post, unless the reader has seen the story already.
def story_outcome(post_id, candidates, answer):
	index = answer["story"]
	if index == None:
		return {"story": post_id, "novelty": [{"post": post_id, "novelty": 100}]}
	candidate = candidates[index]
	if answer["better"] and not candidate["seen"]:
		return {"story": candidate["story"], "novelty": [{"post": post_id, "novelty": 100}, {"post": candidate["post"]["id"], "novelty": STORY_DUPLICATE}]}
	return {"story": candidate["story"], "novelty": [{"post": post_id, "novelty": STORY_DUPLICATE}]}

# The recent stories a post might belong to: those with a post sharing one of
# its tags, most shared tags first. Each comes with its best post, and whether
# the reader has seen any of its posts.
def story_candidates(feed_id, post_id, labels):
	placeholders = ", ".join(["?" for _ in labels])
	parameters = [feed_id, post_id, mochi.time.now() - STORY_WINDOW] + labels + [STORY_CANDIDATES]
	rows = mochi.db.rows("select m.story as story, count(*) as shared, max(m.created) as latest from posts m join tags t on t.object=m.id where m.feed=? and m.id!=? and m.story!='' and m.created>? and t.label in (" + placeholders + ") group by m.story order by shared desc, latest desc limit ?", *parameters) or []
	candidates = []
	for row in rows:
		best = mochi.db.row("select id, body, data, credibility, strftime('%Y-%m-%d %H:%M', created, 'unixepoch') as published from posts where feed=? and story=? order by novelty desc, created desc limit 1", feed_id, row["story"])
		if not best:
			continue
		seen = mochi.db.exists("select 1 from posts where feed=? and story=? and read>0", feed_id, row["story"])
		candidates.append({"story": row["story"], "post": best, "seen": seen})
	return candidates

# Place one post in a story and return the novelty changes it made. A post
# already placed is left alone, so a post edited and re-tagged keeps its story.
def story_place(feed_id, post_id, account):
	post = mochi.db.row("select id, body, data, credibility, story, strftime('%Y-%m-%d %H:%M', created, 'unixepoch') as published from posts where id=? and feed=?", post_id, feed_id)
	if not post or post["story"]:
		return []
	labels = [t["label"] for t in mochi.db.rows("select label from tags where object=?", post_id) or []]
	candidates = story_candidates(feed_id, post_id, labels) if labels else []
	answer = {"story": None, "better": False}
	if candidates and account:
		result = mochi.ai.prompt(story_prompt(post, candidates), account=account, tokens=STORY_TOKENS)
		if result["status"] == 200:
			answer = story_parse(result.get("text", ""), len(candidates))
		else:
			mochi.log.debug("story_place: AI call failed post=" + post_id + " status=" + str(result["status"]))
	outcome = story_outcome(post_id, candidates, answer)
	mochi.db.execute("update posts set story=? where id=?", outcome["story"], post_id)
	changes = []
	for item in outcome["novelty"]:
		if mochi.db.exists("select 1 from posts where id=? and novelty!=?", item["post"], item["novelty"]):
			mochi.db.execute("update posts set novelty=? where id=?", item["novelty"], item["post"])
			changes.append(item)
	return changes

# Place a feed's queued posts in their stories, one at a time. Two posts about
# the same story tagged at the same moment would each miss the other if placed
# in parallel, so only the holder of the feed's lock places posts; a pass that
# finds the lock held leaves its post queued for the holder.
def story_drain(feed_id):
	feed_data = mochi.db.row("select ai_mode, ai_account from feeds where id=?", feed_id)
	if not feed_data or feed_data["ai_mode"] != "tag+deduplicate":
		mochi.db.execute("delete from placements where feed=?", feed_id)
		return
	now = mochi.time.now()
	name = "story/" + feed_id
	token = mochi.uid()
	mochi.db.execute("delete from locks where expires <= ?", now)
	mochi.db.execute("insert into locks (name, token, expires) values (?, ?, ?) on conflict do nothing", name, token, now + 400)
	lock = mochi.db.row("select token from locks where name=?", name)
	if not lock or lock["token"] != token:
		return

	account = resolve_ai_account(feed_data.get("ai_account", 0))
	deadline = now + STORY_BUDGET
	changes = []
	finished = True
	for row in mochi.db.rows("select post from placements where feed=? order by queued, post", feed_id) or []:
		if mochi.time.now() >= deadline:
			finished = False
			break
		# Dequeued before placing, so a post whose placement fails is not
		# retried by every later pass.
		mochi.db.execute("delete from placements where post=?", row["post"])
		changes.extend(story_place(feed_id, row["post"], account))

	if changes:
		broadcast_event(feed_id, "post/novelty/batch", {"items": changes})
	mochi.db.execute("delete from locks where name=? and token=?", name, token)

	# Posts queued while this pass held the lock, and any the budget did not
	# reach, are still waiting.
	if mochi.db.exists("select 1 from placements where feed=?", feed_id):
		mochi.schedule.after("schedule_story", {"feed": feed_id}, 0 if finished else 5)

# Scheduled event handler for story placement
def schedule_story(e):
	if e.source != "schedule":
		return
	feed_id = e.data.get("feed", "")
	if feed_id:
		story_drain(feed_id)

# Set AI mode and account for a feed
def action_ai_settings(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id
	feed_id = a.input("feed")
	mode = a.input("mode", "")
	account = a.input("account", "")
	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		a.error.label(404, "errors.feed_not_found")
		return
	is_owner = is_feed_owner(user_id, feed_data)
	is_subscriber = is_user_subscribed(user_id, feed_data["id"])
	if not is_owner and not is_subscriber:
		a.error.label(403, "errors.not_allowed")
		return
	if is_owner:
		if mode not in ("", "tag", "tag+deduplicate"):
			a.error.label(400, "errors.invalid_ai_mode")
			return
	if account and account != "0":
		accounts = mochi.account.list("ai")
		found = False
		for acc in accounts:
			if acc["id"] == account:
				found = True
				break
		if not found:
			a.error.label(400, "errors.ai_account_not_found")
			return
	if is_owner:
		mochi.db.execute("update feeds set ai_mode=?, ai_account=? where id=?", mode, account, feed_data["id"])
	else:
		# Subscribers can only set their own AI account
		mochi.db.execute("update feeds set ai_account=? where id=?", account, feed_data["id"])
	return {"data": {"ok": True}}

# Get custom AI prompts for a feed
def action_ai_prompts_get(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id
	feed_id = a.input("feed")
	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		a.error.label(404, "errors.feed_not_found")
		return
	if not is_feed_owner(user_id, feed_data) and not is_user_subscribed(user_id, feed_data["id"]):
		a.error.label(403, "errors.not_allowed")
		return
	prompts = {}
	if feed_data.get("ai_prompt_new", ""):
		prompts["new"] = feed_data["ai_prompt_new"]
	if feed_data.get("ai_prompt_rank", ""):
		prompts["rank"] = feed_data["ai_prompt_rank"]
	# Also get user-level credibility prompt
	cred_prompt = a.user.preference.get("ai_prompt_credibility")
	if cred_prompt:
		prompts["credibility"] = cred_prompt
	return {"data": {"prompts": prompts, "defaults": AI_PROMPT_DEFAULTS}}

# Set custom AI prompts for a feed
def action_ai_prompts_set(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id
	feed_id = a.input("feed")
	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		a.error.label(404, "errors.feed_not_found")
		return
	is_owner = is_feed_owner(user_id, feed_data)
	is_subscriber = is_user_subscribed(user_id, feed_data["id"])
	if not is_owner and not is_subscriber:
		a.error.label(403, "errors.not_allowed")
		return
	prompt_type = a.input("type")
	prompt_text = a.input("prompt", "")
	if prompt_type not in ("new", "rank", "credibility"):
		a.error.label(400, "errors.invalid_prompt_type")
		return
	if not is_owner and prompt_type != "rank":
		a.error.label(403, "errors.subscribers_rank_only")
		return
	if prompt_type == "credibility":
		# Credibility prompt is per-user
		if prompt_text:
			a.user.preference.set("ai_prompt_credibility", prompt_text)
		else:
			a.user.preference.set("ai_prompt_credibility", "")
	else:
		# Entity prompts are per-feed, one column each
		col = "ai_prompt_" + prompt_type
		mochi.db.execute("update feeds set " + col + "=? where id=?", prompt_text, feed_data["id"])
	return {"data": {"ok": True}}

# List tags for a post
def action_tags_list(a):
	post_id = a.input("post")
	if not post_id:
		a.error.label(400, "errors.missing_post")
		return
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	# View access, for feeds we own AND for replicas. Not the privacy column:
	# action_subscribe never writes it, so it reads 'public' on every replica.
	if not check_access(a, feed["id"], "view"):
		a.error.label(403, "errors.access_denied")
		return
	# Bind the post to the route feed - never list tags for another feed's
	# post - and to the caller: a followers-only post is for the owner and
	# the subscribers.
	viewer = a.user.identity.id if a.user else None
	if not mochi.db.exists("select 1 from posts where id=? and feed=?", post_id, feed["id"]) or not post_viewable(feed["id"], post_id, "post", viewer, viewer_subscribed(viewer, feed["id"], True)):
		a.error.label(404, "errors.post_not_found")
		return
	tags = mochi.db.rows("select id, label, qid, source, relevance from tags where object=?", post_id) or []
	# Enrich with the caller's own interests only; an anonymous caller runs as the
	# owner, so enriching then would leak the owner's interest weights.
	if a.user:
		tags = enrich_tags(tags, get_interest_map())
	return {"data": {"tags": tags}}

# Add a tag to a post
def action_tags_add(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id
	feed_id = a.input("feed")
	post_id = a.input("post")
	label = a.input("label")

	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		a.error.label(404, "errors.feed_not_found")
		return

	post = mochi.db.row("select * from posts where id=? and feed=?", post_id, feed_data["id"])
	if not post:
		a.error.label(404, "errors.post_not_found")
		return

	# Any signed-in user may ask. Tags are shared state: on a feed the caller
	# does not own, the owner's event_tag_add_submit decides, on the comment
	# level.
	label = validate_tag(label)
	if not label:
		a.error.label(400, "errors.invalid_tag")
		return

	# If we own the feed, handle locally
	if owned(feed_data["id"]):
		# Deduplicate
		existing = mochi.db.row("select id, label from tags where object=? and label=?", post_id, label)
		if existing:
			return {"data": existing}

		tag_id = mochi.uid()

		# Resolve QID for the tag label
		results = qid_search(label, "en")
		if results == None:
			# Wikidata did not answer: the tag may well resolve later.
			a.error.label(503, "errors.tags_unavailable")
			return
		if not results:
			a.error.label(400, "errors.could_not_resolve_tag")
			return
		qid = results[0]["qid"]

		# Deduplicate by QID — another tag on this post may already cover the same entity
		existing_qid = mochi.db.row("select id, label, qid, source from tags where object=? and qid=?", post_id, qid)
		if existing_qid:
			return {"data": existing_qid}

		mochi.db.execute("insert into tags (id, object, label, qid, author) values (?, ?, ?, ?, ?)", tag_id, post_id, label, qid, user_id)

		# Broadcast to subscribers
		broadcast_event(feed_data["id"], "tag/add", {"id": tag_id, "object": post_id, "label": label, "qid": qid, "source": "manual", "author": user_id})
		broadcast_websocket(feed_data["id"], {"type": "tag/add", "feed": feed_data["id"], "post": post_id, "tag": {"id": tag_id, "label": label, "qid": qid, "source": "manual"}, "sender": user_id})

		# Update user interests from manual tag
		mochi.interests.adjust(qid, 10)

		return {"data": {"id": tag_id, "label": label, "qid": qid, "source": "manual"}}

	# Not owner — store locally and forward to feed owner via P2P
	tag_id = mochi.uid()

	results = mochi.qid.search(label, "en")
	if results == None:
		# Wikidata did not answer: the tag may well resolve later.
		a.error.label(503, "errors.tags_unavailable")
		return
	if not results:
		a.error.label(400, "errors.could_not_resolve_tag")
		return
	qid = results[0]["qid"]

	# Deduplicate locally
	existing = mochi.db.row("select id, label from tags where object=? and label=?", post_id, label)
	if existing:
		return {"data": existing}

	# Deduplicate by QID — another tag on this post may already cover the same entity
	existing_qid = mochi.db.row("select id, label, qid, source from tags where object=? and qid=?", post_id, qid)
	if existing_qid:
		return {"data": existing_qid}

	mochi.db.execute("insert into tags (id, object, label, qid, source, author) values (?, ?, ?, ?, ?, ?)", tag_id, post_id, label, qid, "manual", user_id)

	mochi.message.send(
		{"from": user_id, "to": feed_data["id"], "service": "feeds", "event": "tag/add/submit"},
		{"post": post_id, "label": label}
	)

	mochi.interests.adjust(qid, 10)

	return {"data": {"id": tag_id, "label": label, "qid": qid, "source": "manual"}}

# Remove a tag from a post
def action_tags_remove(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id
	feed_id = a.input("feed")
	post_id = a.input("post")
	tag_id = a.input("tag")

	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		a.error.label(404, "errors.feed_not_found")
		return

	post = mochi.db.row("select * from posts where id=? and feed=?", post_id, feed_data["id"])
	if not post:
		a.error.label(404, "errors.post_not_found")
		return

	# Any signed-in user may ask; on a feed the caller does not own, the
	# owner's event_tag_remove_submit decides, on the comment level and the
	# tag's author.
	# If we own the feed, handle locally
	if owned(feed_data["id"]):
		mochi.db.execute("delete from tags where id=? and object=?", tag_id, post_id)

		# Broadcast to subscribers
		broadcast_event(feed_data["id"], "tag/remove", {"id": tag_id, "object": post_id})
		broadcast_websocket(feed_data["id"], {"type": "tag/remove", "feed": feed_data["id"], "post": post_id, "tag": tag_id, "sender": user_id})

		return {"data": {"ok": True}}

	# Not owner — forward to feed owner via P2P.
	# Include the label so the owner can find the tag even if the local ID
	# differs from the owner's canonical ID (subscriber generates a temporary
	# ID that hasn't been reconciled yet when delete happens quickly).
	tag_row = mochi.db.row("select label from tags where id=? and object=?", tag_id, post_id)
	label = tag_row["label"] if tag_row else ""
	mochi.message.send(
		{"from": user_id, "to": feed_data["id"], "service": "feeds", "event": "tag/remove/submit"},
		{"post": post_id, "tag": tag_id, "label": label}
	)

	# Delete locally too
	mochi.db.execute("delete from tags where id=? and object=?", tag_id, post_id)

	return {"data": {"ok": True}}

# List all tags used in a feed with counts
def action_feed_tags(a):
	feed_id = a.input("feed")
	if not feed_id:
		a.error.label(400, "errors.missing_feed")
		return

	user_id = a.user.identity.id if a.user else None
	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		a.error.label(404, "errors.feed_not_found")
		return

	# Same view gate as action_view, for owned feeds and replicas. Never gate on
	# the privacy column: action_subscribe never writes it, so every replica reads
	# 'public'.
	if not check_access(a, feed_data["id"], "view"):
		a.error.label(403, "errors.access_denied")
		return

	# Counted over the posts the caller may read: a followers-only post's tags
	# are for the owner and the subscribers, as the listing is (#376).
	visible = visibility_sql("", user_id, viewer_subscribed(user_id, feed_data["id"], True))
	tags = mochi.db.rows("select label, count(*) as count from tags where object in (select id from posts where feed=?" + visible + ") group by label order by count desc", feed_data["id"]) or []
	return {"data": {"tags": tags}}

# Update the user's interests in a post's topics from their own reaction to it:
# never from another's, which reaches this server only to be shown. A reaction
# taken back moves nothing.
def update_interests_from_reaction(post_id, reaction):
	if reaction in REACTIONS_UP:
		delta = 5
	elif reaction in REACTIONS_DOWN:
		delta = -10
	else:
		return
	tags = mochi.db.rows("select qid from tags where object=? and source='ai' and qid != ''", post_id)
	if not tags:
		return
	qids = [t["qid"] for t in tags]
	mochi.interests.adjust(qids, delta)

# Adjust interest weight for a specific tag QID or label
def action_tag_interest(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	qid = a.input("qid")
	label = a.input("label")
	direction = a.input("direction")
	# Resolve QID from label if not provided
	if not qid and label:
		results = qid_search(label, "en")
		if results == None:
			# Wikidata did not answer: the tag may well resolve later.
			a.error.label(503, "errors.tags_unavailable")
			return
		if results and len(results) > 0:
			top = results[0]
			if top["label"].lower() == label.lower():
				qid = top["qid"]
	if not qid:
		a.error.label(400, "errors.could_not_resolve_tag")
		return
	if direction == "up":
		mochi.interests.adjust(qid, 15)
	elif direction == "down":
		mochi.interests.adjust(qid, -20)
	elif direction == "remove":
		mochi.interests.remove(qid)
	else:
		a.error.label(400, "errors.invalid_direction")
		return
	return {"data": {"ok": True}}


# Batch-compute and store interest scores for multiple posts.
# Loads interests once, batch-loads tags, stores results in post_scores.
def score_posts_for_viewer(post_ids, viewer_id):
	if not post_ids:
		return

	interests = mochi.interests.top(100)
	if not interests:
		return
	interest_map = {}
	for i in interests:
		interest_map[i["qid"]] = i["weight"]

	negative_interests = mochi.interests.bottom(100)
	negative_map = {}
	for i in negative_interests:
		negative_map[i["qid"]] = i["weight"]

	# Batch-load AI tags
	placeholders = ", ".join(["?" for _ in post_ids])
	all_tags = mochi.db.rows(
		"select object, qid, relevance from tags where object in (" + placeholders + ") and source='ai' and qid != ''",
		*post_ids
	) or []
	post_tags = {}
	for t in all_tags:
		pid = t["object"]
		if pid not in post_tags:
			post_tags[pid] = []
		post_tags[pid].append(t)

	# Batch-load credibility
	cred_rows = mochi.db.rows(
		"select id, credibility from posts where id in (" + placeholders + ")",
		*post_ids
	) or []
	cred_map = {}
	for r in cred_rows:
		cred_map[r["id"]] = r.get("credibility", 100)

	now_ts = mochi.time.now()
	for pid in post_ids:
		credibility = cred_map.get(pid, 100)
		tags = post_tags.get(pid, [])
		total_score = 0
		worst_penalty = 0
		for t in tags:
			qid = t["qid"]
			relevance = t["relevance"] if t["relevance"] else 0.5
			weight = interest_map.get(qid, 0)
			if weight > 0:
				total_score += credibility * weight * relevance
			neg_weight = negative_map.get(qid, 0)
			if neg_weight < 0:
				penalty = neg_weight * relevance / 10000
				if penalty < worst_penalty:
					worst_penalty = penalty

		if total_score > 0:
			score = total_score * max(0, 1 + worst_penalty)
		elif worst_penalty < 0:
			score = worst_penalty * credibility
		else:
			score = 0
		mochi.db.execute(
			"insert or replace into post_scores (post, viewer, score, computed) values (?, ?, ?, ?)",
			pid, viewer_id, score, now_ts
		)


# Compute match info for displayed posts (which interests matched).
# Lightweight — called only for the final page of posts at view time.
def compute_match_info(posts):
	interests = mochi.interests.top(100)
	if not interests:
		return []
	for p in posts:
		if "effective_score" in p:
			p["_score"] = p["effective_score"]

	return interests


# ai_rank_wait: the seconds between two asks of one feed's AI ranking. The
# schedule row of an ask is gone once it runs, and an ask that fails stores no
# scores, so without the wait every view during or after one asks again.
ai_rank_wait = 900

# ai_rank_claim(feed_id) -> bool: whether this view may ask for the feed's AI
# ranking now, stamping the ask if so; concurrent views claim it once.
def ai_rank_claim(feed_id):
	now = mochi.time.now()
	return mochi.db.execute("update feeds set ranked=? where id=? and ranked<=?", now, feed_id, now - ai_rank_wait) > 0

# AI re-ranking: re-score the top candidates with the LLM.
# ai_rerank(posts) -> list: the posts ordered by the score each one's feed's AI
# ranking gave it, so one feed and All feeds alike. A post its feed has not
# scored yet has its feed scored in the background, at most once each
# ai_rank_wait, and only when the post is among the ones a batch scores; asked
# of any other, every view would send the feed's posts to the AI again.
def ai_rerank(posts):
	if not posts:
		return posts

	# Only re-rank top 50 candidates
	candidates = posts[:50]
	rest = posts[50:]

	by_feed = {}
	for p in candidates:
		by_feed.setdefault(p["feed"], []).append(p["id"])

	cached = {}
	ranked = False
	default = None
	for feed_id, ids in by_feed.items():
		feed = mochi.db.row("select ai_account from feeds where id=?", feed_id)
		if not feed:
			continue
		account = str(feed["ai_account"]) if feed["ai_account"] else ""
		if not account:
			if default == None:
				default = resolve_ai_account(0)
			account = default
		if not account:
			continue
		ranked = True
		places = ", ".join(["?" for _ in ids])
		for row in mochi.db.rows("select post, score from score_cache where feed=? and post in (" + places + ")", feed_id, *ids) or []:
			cached[row["post"]] = row["score"]
		unscored = [i for i in ids if i not in cached]
		if unscored:
			recent = {r["id"]: True for r in mochi.db.rows("select id from posts where feed=? order by created desc limit 50", feed_id) or []}
			if [i for i in unscored if i in recent] and ai_rank_claim(feed_id):
				mochi.schedule.after("schedule_ai_rerank", {"feed": feed_id}, development("ranks/delay", 0))

	if not ranked:
		return posts

	for p in candidates:
		if p["id"] in cached:
			p["_score"] = cached[p["id"]]

	candidates = sorted(candidates, key=lambda p: (-p.get("_score", 0), -p["created"]))
	return candidates + rest

# Background AI rerank — scores posts and updates the cache without blocking page load
def ai_rerank_batch(feed_id):
	feed_data = mochi.db.row("select * from feeds where id=?", feed_id)
	if not feed_data:
		return
	account = resolve_ai_account(feed_data.get("ai_account", 0))
	if not account:
		return

	# Get recent posts to score
	posts = mochi.db.rows("select * from posts where feed=? order by created desc limit 50", feed_id)
	if not posts:
		return

	# Load tags for scoring
	post_ids = [p["id"] for p in posts]
	placeholders = ", ".join(["?" for _ in post_ids])
	all_tags = mochi.db.rows(
		"select object, label, qid, relevance from tags where object in (" + placeholders + ") and source='ai' and qid != ''",
		*post_ids
	) or []
	post_tags = {}
	for t in all_tags:
		pid = t["object"]
		if pid not in post_tags:
			post_tags[pid] = []
		post_tags[pid].append(t)

	# Build interest summary
	interests = mochi.interests.top(100)
	summary = mochi.interests.summary()
	if not summary:
		interest_labels = [i["qid"] for i in interests] if interests else []
		summary = ", ".join(interest_labels[:15])

	# Build post summaries for the prompt
	post_lines = []
	for i, p in enumerate(posts):
		tags = post_tags.get(p["id"], [])
		tag_labels = [t["label"] for t in tags if t.get("label")]
		tag_str = ", ".join(tag_labels[:5]) if tag_labels else "none"
		cred = p.get("credibility", 100)
		post_lines.append(str(i) + ". [" + tag_str + "] (credibility: " + str(cred) + ") " + post_prompt(p, 200))

	prompt = get_ai_prompt(feed_id, "rank").replace("{{interests}}", summary).replace("{{posts}}", "\n".join(post_lines))

	result = mochi.ai.prompt(prompt, account=account)
	if result["status"] != 200:
		return

	# Parse scores
	text = result["text"].strip()
	if text.startswith("```"):
		lines = text.split("\n")
		text = "\n".join(lines[1:-1])
	scores = json.decode(text, None)
	if type(scores) != "list" or not scores:
		return

	# Apply scores and update cache
	now_ts = mochi.time.now()
	for s in scores:
		if type(s) != "dict":
			continue
		idx = s.get("index", -1)
		sc = s.get("score", 0)
		if type(idx) == "int" and idx >= 0 and idx < len(posts):
			mochi.db.execute("insert or replace into score_cache (feed, post, score, computed) values (?, ?, ?, ?)",
				feed_id, posts[idx]["id"], sc, now_ts)

# ---- Saved posts ---- Per-user rows in this app's own database. Each stores a
# JSON snapshot of the post so the saved list renders from one local query
# without fanning out to feeds that may be offline.

# List the current user's saved posts, most recently saved first. Each
# snapshot names the row's own post and feed (id, feedId), which the clients
# key, open and remove a saved post by, whatever wrote it: a copy from before
# the import and the Mastodon interface wrote the clients' shape carries
# neither, or the feed under another key.
def action_saved_list(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	rows = mochi.db.rows("select feed, post, data, created from saved where user=? order by created desc", a.user.identity.id)
	posts = []
	for r in rows:
		item = json.decode(r["data"], None)
		if type(item) == "dict":
			item["id"] = r["post"]
			if r["feed"]:
				item["feedId"] = r["feed"]
			for old, new in (("feed_name", "feedName"), ("feed_fingerprint", "feedFingerprint")):
				if item.get(new) == None and type(item.get(old)) == "string":
					item[new] = item[old]
			# "created" is the saved-at time; the post snapshot is nested under
			# "post" so its own "created" (post time) is preserved.
			posts.append({"post": item, "created": r["created"]})
	return {"data": {"saved": posts, "total": len(posts)}}

# Save a post (idempotent). "post" is the post's id; "data" is a JSON snapshot
# of the post object to render later. Re-saving an already-saved post refreshes
# the stored snapshot without changing its saved-at time.
def action_saved_add(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	post = a.input("post")
	if not post:
		a.error.label(400, "errors.post_id_required")
		return
	data = a.input("data")
	if not data or json.decode(data, None) == None:
		a.error.label(400, "errors.invalid_data")
		return
	saved_set(a.user.identity.id, saved_feed(a.input("feed"), data), post, data)
	return {"data": {"saved": True}}

# saved_feed(given, data) -> the feed a saved post is of: the one the request
# names, or for a client that names none, the one its stored copy names
# (feedId as the web and Android clients, an import and the Mastodon interface
# write it, feed as the last two wrote it before); "" when neither does.
def saved_feed(given, data):
	if type(given) == "string" and given:
		return given if len(given) <= 100 else ""
	copy = json.decode(data, None) if type(data) == "string" else data
	if type(copy) != "dict":
		return ""
	for key in ("feedId", "feed"):
		value = copy.get(key)
		if type(value) == "string" and value and len(value) <= 100:
			return value
	return ""

# Replace the stored snapshot of a post the user has already saved, so a copy
# saved before the snapshot carried a field shows it. Never saves a post: one
# removed on another page stays removed.
def action_saved_refresh(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	post = a.input("post")
	if not post:
		a.error.label(400, "errors.post_id_required")
		return
	data = a.input("data")
	if not data or json.decode(data, None) == None:
		a.error.label(400, "errors.invalid_data")
		return
	# Only the copy saved from the same feed: a post another feed relays under
	# a saved post's id must not overwrite it.
	feed = saved_feed(a.input("feed"), data)
	mochi.db.execute("update saved set data=? where user=? and feed=? and post=?", data, a.user.identity.id, feed, post)
	return {"data": {"saved": mochi.db.exists("select 1 from saved where user=? and feed=? and post=?", a.user.identity.id, feed, post)}}

# saved_snapshot(post, feed) -> the copy of a stored post its saved view shows,
# in the shape the web and Android clients save a post in (toSnapshot), for a
# post saved on the server's side: by an import of an account's bookmarks, or
# through the Mastodon interface. feed is the post's feed row, or None.
def saved_snapshot(post, feed):
	data = json.decode(post.get("data", "") or "{}", None)
	name = feed.get("name", "") if feed else ""
	# The author a card shows is the feed's name, as the clients show a post.
	return {
		"id": post["id"], "feedId": post["feed"],
		"feedName": name, "feedFingerprint": feed.get("fingerprint", "") if feed else "",
		"author": name, "created": post["created"], "body": post["body"],
		"data": data if type(data) == "dict" else {},
		"warning": post.get("warning") or "", "sensitive": bool(post.get("sensitive")),
		"visibility": post.get("visibility") or "public", "language": post.get("language") or "",
	}

# saved_set saves a post of a feed for the user with the data its saved view
# shows, or changes that data where it is saved.
def saved_set(user, feed, post, data):
	existing = mochi.db.row("select id from saved where user=? and feed=? and post=?", user, feed, post)
	if existing:
		mochi.db.execute("update saved set data=? where id=?", data, existing["id"])
	else:
		mochi.db.execute("insert or ignore into saved ( id, user, feed, post, data, created ) values ( ?, ?, ?, ?, ?, ? )", mochi.uid(), user, feed, post, data, mochi.time.now())

# Remove a saved post. Idempotent: removing a post that is not saved is a no-op.
def action_saved_remove(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	post = a.input("post")
	if not post:
		a.error.label(400, "errors.post_id_required")
		return
	# The post of the feed named. A client from before saved posts were keyed
	# on their feed (an Android client before it named one) names none, and
	# removes the post from every feed it was saved from.
	feed = a.input("feed")
	if feed != None:
		mochi.db.execute("delete from saved where user=? and feed=? and post=?", a.user.identity.id, feed, post)
	else:
		mochi.db.execute("delete from saved where user=? and post=?", a.user.identity.id, post)
	return {"data": {"saved": False}}

# Remove all of the current user's saved posts.
def action_saved_clear(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	mochi.db.execute("delete from saved where user=?", a.user.identity.id)
	return {"data": {"saved": True}}


# database_upgrade: post-squash migration ladder (baseline is schema 1).
def database_upgrade(version):
	if version == 2:
		# Per-feed AI prompt columns, missing on databases created before they were in
		# database_create.
		columns = [c["name"] for c in mochi.db.table("feeds")]
		for column in ["ai_prompt_new", "ai_prompt_batch", "ai_prompt_rank"]:
			if column not in columns:
				mochi.db.execute("alter table feeds add column " + column + " text not null default ''")
	if version == 3:
		# Rebuild posts/comments/reactions whose foreign keys still name the renamed
		# table "feed"; gated on the stale schema text. The _new tables reference
		# posts_new so the final rename rewrites them to posts; drop children before
		# the parent.
		row = mochi.db.row("select sql from sqlite_master where type='table' and name='posts'")
		if row and "referencesfeed(" in row["sql"].replace(" ", "").replace('"', ""):
			mochi.db.execute("create table posts_new ( id text not null primary key, feed references feeds( id ), body text not null, data text not null default '', format text not null default 'markdown', created integer not null, updated integer not null, edited integer not null default 0, up integer not null default 0, down integer not null default 0, mmdd text not null default '', author text not null default '', read integer not null default 0, novelty integer not null default 100, credibility integer not null default 100 )")
			mochi.db.execute("insert into posts_new ( id, feed, body, data, format, created, updated, edited, up, down, mmdd, author, read, novelty, credibility ) select id, feed, body, data, format, created, updated, edited, up, down, mmdd, author, read, novelty, credibility from posts")
			mochi.db.execute("create table comments_new ( id text not null primary key, feed references feeds( id ), post references posts_new( id ), parent text not null, subscriber text not null, name text not null, body text not null, format text not null default 'text', created integer not null, edited integer not null default 0 )")
			mochi.db.execute("insert into comments_new ( id, feed, post, parent, subscriber, name, body, format, created, edited ) select id, feed, post, parent, subscriber, name, body, format, created, edited from comments")
			mochi.db.execute("create table reactions_new ( feed references feeds( id ), post references posts_new( id ), comment text not null default '', subscriber text not null, name text not null, reaction text not null default '', primary key ( feed, post, comment, subscriber ) )")
			mochi.db.execute("insert into reactions_new ( feed, post, comment, subscriber, name, reaction ) select feed, post, comment, subscriber, name, reaction from reactions")
			mochi.db.execute("drop table reactions")
			mochi.db.execute("drop table comments")
			mochi.db.execute("drop table posts")
			mochi.db.execute("alter table posts_new rename to posts")
			mochi.db.execute("alter table comments_new rename to comments")
			mochi.db.execute("alter table reactions_new rename to reactions")
			mochi.db.execute("create index if not exists posts_feed on posts( feed )")
			mochi.db.execute("create index if not exists posts_created on posts( created )")
			mochi.db.execute("create index if not exists posts_updated on posts( updated )")
			mochi.db.execute("create index if not exists posts_mmdd on posts( feed, mmdd )")
			mochi.db.execute("create index if not exists comments_feed on comments( feed )")
			mochi.db.execute("create index if not exists comments_post on comments( post )")
			mochi.db.execute("create index if not exists comments_parent on comments( parent )")
			mochi.db.execute("create index if not exists comments_created on comments( created )")
			mochi.db.execute("create index if not exists reactions_post on reactions( post )")
			mochi.db.execute("create index if not exists reactions_comment on reactions( comment )")
		# Drop the broadcast tables left behind when broadcast state moved to the
		# per-app system DB; inert, but stale copies mislead diagnosis.
		for table in ["sequence", "log", "acknowledged", "received"]:
			mochi.db.execute("drop table if exists " + table)
	if version == 4 or version == 5 or version == 6:
		# Attachments move from core's store into this database (shared library). Both
		# calls are idempotent, so the step is safe under any of these numbers.
		attachment_schema_create()
		attachment_migrate()

	if version == 7:
		# A comment may be anchored to one of its post's attachments: the
		# discussion stays one thread, but a remark about a particular photo
		# can say which. Empty for an ordinary comment. Idempotent via the
		# column list, since a failed step re-runs under the next number.
		if not any([c["name"] == "attachment" for c in mochi.db.table("comments")]):
			mochi.db.execute("alter table comments add column attachment text not null default ''")

	if version == 8:
		# The posts this user follows, and their per-feed notification switches.
		mochi.db.execute("create table if not exists follows ( feed text not null, post text not null, primary key ( feed, post ) )")
		mochi.db.execute("create table if not exists notifications ( feed text not null, kind text not null, enabled integer not null, primary key ( feed, kind ) )")

	if version == 9:
		# Posts are grouped into stories. Every existing post becomes a story of
		# its own, and the novelty the old comparison pass gave posts is cleared:
		# it compared only posts that arrived together.
		if not any([c["name"] == "story" for c in mochi.db.table("posts")]):
			mochi.db.execute("alter table posts add column story text not null default ''")
		mochi.db.execute("update posts set story=id where story=''")
		mochi.db.execute("update posts set novelty=100 where novelty!=100")
		mochi.db.execute("create index if not exists posts_story on posts( feed, story )")

	if version == 10:
		# Accounts on other networks: the publish lists, the copies and the
		# record of their ids, the accounts' job cursors, and the moment an
		# account source polls from.
		publish_schema_create()

	if version == 11:
		# The same tables again: a database whose step to 10 ran while the
		# functions were not yet loaded was left at 10 without them.
		publish_schema_create()
		mochi.db.execute("create table if not exists placements ( post text not null primary key, feed text not null, queued integer not null )")
		mochi.db.execute("create index if not exists placements_feed on placements( feed, queued )")
		mochi.db.execute("create table if not exists locks ( name text not null primary key, token text not null, expires integer not null default 0 )")
		# The comparison pass's prompt went with it.
		if any([c["name"] == "ai_prompt_batch" for c in mochi.db.table("feeds")]):
			mochi.db.execute("alter table feeds drop column ai_prompt_batch")
	if version == 12:
		# A hosted account's address and page on the publish list (phase 15).
		publish_schema_create()
	if version == 13:
		# A fediverse address is written @name@domain; the list kept the
		# name@domain of the account's earlier identifier.
		mochi.db.execute("update publish set address='@'||address where address!='' and address not like '@%'")
	if version == 14:
		# Fediverse interactions (phase 16): a comment from another network
		# keeps its id there, its author's page and the account it came
		# through; a post counts its boosts; a comment published as a reply
		# keeps its copies.
		columns = [c["name"] for c in mochi.db.table("comments")]
		for column in ["remote", "page", "account"]:
			if column not in columns:
				mochi.db.execute("alter table comments add column " + column + " text not null default ''")
		if "boosts" not in [c["name"] for c in mochi.db.table("posts")]:
			mochi.db.execute("alter table posts add column boosts integer not null default 0")
		replies_schema_create()
	if version == 15:
		# Following on the fediverse (phase 17): a post carries its
		# visibility, content warning, sensitive flag, pin, language and,
		# for a post from another network, its id there, with its author's
		# id in the author column; a source goes through a hosted account;
		# polls, keyword filters and a follows import keep tables.
		features_schema_create()
	if version == 16:
		# Following and interacting on Bluesky (phase 19): the likes a hosted
		# account made of posts from Bluesky, and the feeds published as
		# Bluesky custom feeds.
		bluesky_schema_create()
	if version == 17 or version == 18:
		# 18 repeats 17 for an install whose 17 failed: the server moves past a
		# step that errors, and the indexes are made if not there already.
		posts_index_create()
	if version == 19:
		# A subscriber's history is sent once (joined), and what the owner
		# removes while a subscriber takes the schema is kept from it.
		if not any([c["name"] == "joined" for c in mochi.db.table("subscribers")]):
			mochi.db.execute("alter table subscribers add column joined integer not null default 0")
		withheld_schema_create()
	if version == 20:
		# A like sent from an account is kept by what it likes, a post or now
		# a comment.
		if any([c["name"] == "post" for c in mochi.db.table("likes")]):
			mochi.db.execute("alter table likes rename column post to object")
	if version == 21:
		# A comment's reply on another network keeps the id there of what it
		# answers.
		replies_schema_create()
	if version == 22:
		# The people an import could not add yet wait on their server.
		waiting_schema_create()
	if version == 23:
		# A subscriber pulls a feed's history from its schema; the owner no
		# longer pushes it, so it no longer marks whom it was sent to.
		if any([c["name"] == "joined" for c in mochi.db.table("subscribers")]):
			mochi.db.execute("alter table subscribers drop column joined")

	if version == 24:
		# What All feeds does on opening is bounded by stamps: ranked, when a
		# feed's AI ranking was last asked for; notified, when the feed last
		# raised a notification not yet cleared; filled, when All feeds last
		# started a run-out fill again; and the user's upkeep, when All feeds
		# last did it. A feed held before the stamp may have notifications
		# unread, so the first All feeds clears them.
		columns = [c["name"] for c in mochi.db.table("feeds")]
		if "ranked" not in columns:
			mochi.db.execute("alter table feeds add column ranked integer not null default 0")
		if "notified" not in columns:
			mochi.db.execute("alter table feeds add column notified integer not null default 0")
			mochi.db.execute("update feeds set notified=1")
		if "filled" not in columns:
			mochi.db.execute("alter table feeds add column filled integer not null default 0")
		if not any([c["name"] == "upkeep" for c in mochi.db.table("settings")]):
			mochi.db.execute("alter table settings add column upkeep integer not null default 0")
		mochi.db.execute("insert or ignore into settings ( id, sort ) values ( 1, '' )")

	if version == 25:
		# An attachment row's owner is its object and kind: a comment's rows
		# are kept apart from a post's, whose ids may meet. Every row so far
		# is an object's, so the comments' rows are marked. An id both a post
		# and a comment hold came from a peer's choice, as did the comment's
		# subscriber and any remote row's creator, so its rows stay the post's.
		attachment_schema_kind()
		mochi.db.execute("update attachments set kind='comment' where kind='object' and object in (select id from comments) and object not in (select id from posts)")

	if version == 26:
		# A tag keeps who added it, so a subscriber removes only their own: a
		# tag there before is nobody's, and only the owner or a manager
		# removes it. And an access level is a ceiling: every level stored as
		# a single allow is written again with a deny above it.
		if not any([c["name"] == "author" for c in mochi.db.table("tags")]):
			mochi.db.execute("alter table tags add column author text not null default ''")
		access_rewrite()

	if version == 27:
		# A group's "No access" is one "*" deny, which core takes as a veto
		# over every group's grant on the feed (access_ceiling): a group given
		# none before, a deny of each level, is written so again.
		access_veto()

	if version == 28:
		# A boost from another network is kept by who made it, so a boost
		# repeated counts once and only its maker's undoing takes it away. The
		# counts so far stay as they are.
		boosts_schema_create()

	if version == 29:
		# The categories a web feed's posts wait to have made tags are kept
		# here rather than in the step that makes them, whose data core caps
		# at 4 KB: a poll bringing many categorised items failed to book it.
		categories_schema_create()

	if version == 30:
		# A subscriber's tag waiting for Wikidata is kept here, once per post
		# and label, for one step per feed to make, rather than as a step of
		# its own for each tag sent.
		submissions_schema_create()

	if version == 31:
		# A status a linked Mastodon account published for a comment is kept
		# by its id on the fediverse as well as by its id on the account's
		# server, so the comment's own server knows it when the status
		# reaches it as a Note.
		replies_schema_create()

	if version == 32:
		# The Notes that reach an account naming a comment are kept, so a
		# copy a comment's event claims counts by its Note, whichever came
		# first, without reading it from the network.
		replies_schema_create()
	if version == 33:
		# Those no claim names are let go by age.
		replies_schema_create()
	if version == 34:
		# A confirmation keeps who wrote the copy, so a claim counts only
		# under its writer's address; and a claim no Note confirms is read
		# from its network once, its check booked and run.
		replies_schema_create()
	if version == 35:
		# A confirmation keeps the copy's own page, which a confirmed claim
		# shows in place of the page the claim gave.
		replies_schema_create()
	if version == 36:
		# The access notices feeds not held here raised are counted here,
		# where the count lasts, rather than in the cache by the sender's peer.
		notices_schema_create()
	if version == 37:
		# A confirmation keeps whether its copy named the comment and its
		# feed, which alone folds a comment the copy was taken as before
		# (reply_fold). One kept before reads as not.
		replies_schema_create()
	if version == 38:
		# A saved post is keyed on its feed as well as its id, so two feeds'
		# posts sharing an id are two saved posts, and one feed cannot write
		# over another's saved copy. The feed comes from the stored copy:
		# feedId as the web and Android clients write it, feed as the
		# Mastodon interface and an import do.
		if "feed" not in [c["name"] for c in mochi.db.table("saved")]:
			mochi.db.execute("create table saved_keyed ( id text not null primary key, user text not null, feed text not null default '', post text not null, data text not null default '', created integer not null, unique ( user, feed, post ) )")
			mochi.db.execute("insert or ignore into saved_keyed ( id, user, feed, post, data, created ) select id, user, case when json_valid(data) then coalesce(json_extract(data, '$.feedId'), json_extract(data, '$.feed'), '') else '' end, post, data, created from saved")
			mochi.db.execute("drop table saved")
			mochi.db.execute("alter table saved_keyed rename to saved")
			mochi.db.execute("create index if not exists saved_user_created on saved( user, created )")
	if version == 39:
		# A post and a comment keep the ids their writer picked as mentioned,
		# so an edit tells by id who it mentions anew.
		mentions_schema_create()
	if version == 40:
		# A post's copies on other networks are made by a scheduled step once
		# the create has answered (publishing); a web feed's article images
		# are looked up by one (images); a comment kept without its owner's
		# answer says so (comments.pending); and the access notices a feed
		# relays are counted apart (notices.relay).
		publishing_schema_create()
		images_schema_create()
		pending_schema_create()
		relay_schema_create()
	if version == 41:
		# A like from a web page keeps the page's address (reactions.remote),
		# so a web mention finds only the likes web mentions made.
		remote_schema_create()

# publishing_schema_create lays the table of the posts whose copies on other
# networks a scheduled step makes (schedule_post_publish): the accounts the
# writer chose, as a JSON list, or '' for the feed's own; and its state,
# 'pending' until the step has run and 'failed', with what the copies went
# without (unsent, a JSON list of lines), where it could not make them all.
def publishing_schema_create():
	mochi.db.execute("create table if not exists publishing ( post text not null primary key, feed text not null, accounts text not null default '', state text not null default 'pending', unsent text not null default '', created integer not null )")
	mochi.db.execute("create index if not exists publishing_feed on publishing( feed )")

# images_schema_create lays the table of the web feed posts whose article
# image is still to be looked up (schedule_rss_images): the item's link, and
# when it was booked.
def images_schema_create():
	mochi.db.execute("create table if not exists images ( post text not null primary key, feed text not null, link text not null, created integer not null )")
	mochi.db.execute("create index if not exists images_feed on images( feed, created )")

# pending_schema_create lays the mark of a comment this server keeps for a
# feed held elsewhere whose owner did not answer its send: 1 until a resend
# is answered.
def pending_schema_create():
	if "pending" not in [c["name"] for c in mochi.db.table("comments")]:
		mochi.db.execute("alter table comments add column pending integer not null default 0")

# relay_schema_create lays the feed a counted access notice was relayed
# through, '' for one a feed told for itself (access_granted_counted).
def relay_schema_create():
	if "relay" not in [c["name"] for c in mochi.db.table("notices")]:
		mochi.db.execute("alter table notices add column relay text not null default ''")
	mochi.db.execute("create index if not exists notices_relay on notices( relay, created )")

# remote_schema_create lays the address a like from a web page is known by
# (function_webmention_receive), '' for a reaction from anyone else.
def remote_schema_create():
	if "remote" not in [c["name"] for c in mochi.db.table("reactions")]:
		mochi.db.execute("alter table reactions add column remote text not null default ''")

# mentions_schema_create lays the column of the ids a post's or comment's
# writer picked as mentioned: a JSON list, or '' where the writer's client
# sent none (its text's names then stand for them).
def mentions_schema_create():
	for table in ("posts", "comments"):
		if "mentions" not in [c["name"] for c in mochi.db.table(table)]:
			mochi.db.execute("alter table " + table + " add column mentions text not null default ''")

# notices_schema_create lays the table of when each access notice of a feed
# not held here was raised (access_granted_counted), kept for an hour.
def notices_schema_create():
	mochi.db.execute("create table if not exists notices ( created integer not null )")
	mochi.db.execute("create index if not exists notices_created on notices( created )")

# categories_schema_create lays the table of the categories a web feed's post
# waits to have made tags (schedule_rss_tags): its labels as a JSON list (or,
# once Wikidata has not answered for them, {"labels": [...], "since": time}),
# and whether the feed tagged with AI when it came, which holds back its
# sending.
def categories_schema_create():
	mochi.db.execute("create table if not exists categories ( post text not null primary key, feed text not null, labels text not null, ai integer not null default 0 )")
	mochi.db.execute("create index if not exists categories_feed on categories( feed )")

# submissions_schema_create lays the table of the tags subscribers added that
# wait for Wikidata to answer (schedule_tag_submit): one row a post, label and
# subscriber who added it, with since when Wikidata has not answered for it.
def submissions_schema_create():
	mochi.db.execute("create table if not exists submissions ( post text not null, label text not null, feed text not null, author text not null, since integer not null, primary key ( post, label, author ) )")
	mochi.db.execute("create index if not exists submissions_feed on submissions( feed )")

# boosts_schema_create lays the table of the boosts from other networks of a
# post the user's accounts published: one row a person, by their id there.
def boosts_schema_create():
	mochi.db.execute("create table if not exists boosts ( post text not null, actor text not null, created integer not null, primary key ( post, actor ) )")

# withheld_schema_create lays the table of what an owner removed while this
# subscriber was still taking the feed's schema: a post, a comment, or a
# reaction as post/comment/subscriber.
def withheld_schema_create():
	mochi.db.execute("create table if not exists withheld ( feed text not null, object text not null, primary key ( feed, object ) )")

# waiting_schema_create lays the table of the people a follows import could
# not add yet, since their web feed is on a server the app may not read: kept
# by feed and the person's address, with the server they wait on.
def waiting_schema_create():
	mochi.db.execute("create table if not exists waiting ( feed text not null, server text not null, network text not null, identifier text not null, name text not null default '', created integer not null, primary key ( feed, identifier ) )")

# posts_index_create lays the indexes a feed's unread count and a feed's page of
# posts read: each was a search of the feed's posts and a sort of all of them.
def posts_index_create():
	mochi.db.execute("create index if not exists posts_unread on posts( feed, read, created )")
	mochi.db.execute("create index if not exists posts_newest on posts( feed, created )")

def bluesky_schema_create():
	"""The tables of phase 19, made at creation and by the migration alike:
	the like an account sent of a post or a comment from another network, by
	its id there, and the generator record a feed is published as from an
	account."""
	mochi.db.execute("create table if not exists likes ( object text not null, account text not null, remote text not null, created integer not null, primary key ( object, account ) )")
	mochi.db.execute("create table if not exists generators ( feed text not null, account text not null, uri text not null, created integer not null, primary key ( feed, account ) )")

def features_schema_create():
	"""The columns and tables of phase 17, made at creation and by the
	migration alike."""
	columns = [c["name"] for c in mochi.db.table("posts")]
	for column, definition in [("visibility", "text not null default 'public'"), ("warning", "text not null default ''"), ("sensitive", "integer not null default 0"), ("pinned", "integer not null default 0"), ("language", "text not null default ''"), ("remote", "text not null default ''")]:
		if column not in columns:
			mochi.db.execute("alter table posts add column " + column + " " + definition)
	mochi.db.execute("create index if not exists posts_remote on posts( remote )")
	if "account" not in [c["name"] for c in mochi.db.table("sources")]:
		mochi.db.execute("alter table sources add column account text not null default ''")
	mochi.db.execute("create table if not exists votes ( post text not null, option integer not null, voter text not null, created integer not null, primary key ( post, option, voter ) )")
	mochi.db.execute("create table if not exists filters ( id text not null primary key, feed text not null, phrase text not null, created integer not null )")
	mochi.db.execute("create index if not exists filters_feed on filters( feed )")
	mochi.db.execute("create table if not exists imports ( id text not null primary key, feed text not null, account text not null default '', addresses text not null, position integer not null default 0, created integer not null )")

def database_create():
	mochi.db.execute("create table if not exists feeds ( id text not null primary key, name text not null, privacy text not null default 'public', subscribers integer not null default 0, updated integer not null, server text not null default '', fingerprint text not null default '', read integer not null default 0, banner text not null default '', ai_mode text not null default '', ai_account integer not null default 0, ai_prompt_new text not null default '', ai_prompt_rank text not null default '', sort text not null default '', synced integer not null default 0, populated integer not null default 1, ranked integer not null default 0, notified integer not null default 0, filled integer not null default 0 )")
	mochi.db.execute("create index if not exists feeds_name on feeds( name )")
	mochi.db.execute("create index if not exists feeds_updated on feeds( updated )")
	mochi.db.execute("create index if not exists feeds_fingerprint on feeds( fingerprint )")

	mochi.db.execute("create table if not exists subscribers ( feed references feeds( id ), id text not null, name text not null default '', primary key ( feed, id ) )")
	mochi.db.execute("create index if not exists subscriber_id on subscribers( id )")

	mochi.db.execute("create table if not exists posts ( id text not null primary key, feed references feeds( id ), body text not null, data text not null default '', format text not null default 'markdown', created integer not null, updated integer not null, edited integer not null default 0, up integer not null default 0, down integer not null default 0, boosts integer not null default 0, mmdd text not null default '', author text not null default '', read integer not null default 0, novelty integer not null default 100, credibility integer not null default 100, story text not null default '' )")
	mochi.db.execute("create index if not exists posts_feed on posts( feed )")
	mochi.db.execute("create index if not exists posts_created on posts( created )")
	mochi.db.execute("create index if not exists posts_updated on posts( updated )")
	mochi.db.execute("create index if not exists posts_mmdd on posts( feed, mmdd )")
	mochi.db.execute("create index if not exists posts_story on posts( feed, story )")
	posts_index_create()
	withheld_schema_create()
	boosts_schema_create()
	categories_schema_create()
	submissions_schema_create()

	# Posts waiting to be placed in a story, and the per-feed lock that lets one
	# pass place them at a time.
	mochi.db.execute("create table if not exists placements ( post text not null primary key, feed text not null, queued integer not null )")
	mochi.db.execute("create index if not exists placements_feed on placements( feed, queued )")
	mochi.db.execute("create table if not exists locks ( name text not null primary key, token text not null, expires integer not null default 0 )")

	mochi.db.execute("create table if not exists comments ( id text not null primary key, feed references feeds( id ), post references posts( id ), parent text not null, subscriber text not null, name text not null, body text not null, format text not null default 'text', created integer not null, edited integer not null default 0, attachment text not null default '', remote text not null default '', page text not null default '', account text not null default '' )")
	mochi.db.execute("create index if not exists comments_feed on comments( feed )")
	mochi.db.execute("create index if not exists comments_post on comments( post )")
	mochi.db.execute("create index if not exists comments_parent on comments( parent )")
	mochi.db.execute("create index if not exists comments_created on comments( created )")

	mochi.db.execute("create table if not exists reactions ( feed references feeds( id ), post references posts( id ), comment text not null default '', subscriber text not null, name text not null, reaction text not null default '', primary key ( feed, post, comment, subscriber ) )")
	mochi.db.execute("create index if not exists reactions_post on reactions( post )")
	mochi.db.execute("create index if not exists reactions_comment on reactions( comment )")

	# The posts this user follows: every reply and reaction in them notifies. A
	# post is followed on writing it or commenting on it, and by choice.
	mochi.db.execute("create table if not exists follows ( feed text not null, post text not null, primary key ( feed, post ) )")

	# This user's notification switches per feed, where they differ from
	# NOTIFICATION_DEFAULTS.
	mochi.db.execute("create table if not exists notifications ( feed text not null, kind text not null, enabled integer not null, primary key ( feed, kind ) )")

	mochi.db.execute("create table if not exists rss ( token text not null primary key, entity text not null, mode text not null, created integer not null, unique(entity, mode) )")
	mochi.db.execute("create index if not exists rss_entity on rss( entity )")

	mochi.db.execute("create table if not exists sources ( id text not null primary key, feed references feeds( id ), type text not null, url text not null, name text not null default '', credibility integer not null default 100, base integer not null default 300, max integer not null default 86400, interval integer not null default 300, next integer not null default 0, jitter integer not null default 60, changed integer not null default 0, etag text not null default '', modified text not null default '', ttl integer not null default 0, fetched integer not null default 0, transform text not null default '' )")
	mochi.db.execute("create index if not exists sources_feed on sources( feed )")
	mochi.db.execute("create index if not exists sources_next on sources( next )")
	mochi.db.execute("create index if not exists sources_type on sources( type )")

	mochi.db.execute("create table if not exists source_posts ( source text not null references sources( id ), post text not null, guid text not null default '', primary key ( source, post ) )")
	mochi.db.execute("create unique index if not exists source_posts_source_guid on source_posts( source, guid )")
	mochi.db.execute("create index if not exists source_posts_post on source_posts( post )")

	mochi.db.execute("create table if not exists tags ( id text not null primary key, object text not null, label text not null, qid text not null default '', relevance real not null default 0.0, source text not null default 'manual', author text not null default '' )")
	mochi.db.execute("create index if not exists tags_object on tags( object )")
	mochi.db.execute("create index if not exists tags_label on tags( label )")
	mochi.db.execute("create index if not exists tags_qid on tags( qid )")
	mochi.db.execute("create unique index if not exists tags_object_label on tags( object, label )")

	mochi.db.execute("create table if not exists post_scores ( post text not null, viewer text not null, score real not null default 0, computed integer not null default 0, primary key ( post, viewer ) )")
	mochi.db.execute("create index if not exists post_scores_viewer on post_scores( viewer )")

	mochi.db.execute("create table if not exists score_cache ( feed text not null, post text not null, score real not null default 0, computed integer not null default 0, primary key ( feed, post ) )")

	mochi.db.execute("create table if not exists poll_locks ( feed text not null primary key, token text not null, expires integer not null default 0 )")

	mochi.db.execute("create table if not exists settings ( id integer primary key check ( id = 1 ), sort text not null default '', upkeep integer not null default 0 )")
	mochi.db.execute("insert or ignore into settings ( id, sort ) values ( 1, '' )")

	mochi.db.execute("create table if not exists saved ( id text not null primary key, user text not null, feed text not null default '', post text not null, data text not null default '', created integer not null, unique ( user, feed, post ) )")
	publish_schema_create()
	features_schema_create()
	bluesky_schema_create()
	waiting_schema_create()
	notices_schema_create()
	mentions_schema_create()
	publishing_schema_create()
	images_schema_create()
	pending_schema_create()
	relay_schema_create()
	remote_schema_create()
	mochi.db.execute("create index if not exists saved_user_created on saved( user, created )")

	# Attachments now live in this database, owned by the shared library.
	attachment_schema_create()
	attachment_schema_kind()


# compute_mmdd(timestamp) -> string: the month and day a post's mmdd column
# holds ("0218"), in UTC.
def compute_mmdd(timestamp):
	row = mochi.db.row("select strftime('%m%d', ?, 'unixepoch') as mmdd", timestamp)
	return row["mmdd"] if row else ""

# local_date(timestamp) -> string: the date in the user's own time zone
# ("2026-02-18"), the day memories are counted in.
def local_date(timestamp):
	return mochi.time.local(timestamp, "date")

# memory_days(today) -> list: every UTC month and day a post made on today's
# local month and day can hold in its mmdd column. A time zone is less than a
# day from UTC, so they are the day itself and the days either side of it; 29
# February lies between 28 February and 1 March only in a leap year, so it is
# added beside either of them whatever this year is.
def memory_days(today):
	row = mochi.db.row("select strftime('%m%d', ?, '-1 day') as yesterday, strftime('%m%d', ?, '+1 day') as tomorrow", today, today)
	mmdd = today[5:7] + today[8:10]
	days = [row["yesterday"], mmdd, row["tomorrow"]]
	if mmdd in ("0228", "0301") and "0229" not in days:
		days.append("0229")
	return days

# Milestone years for memories: 1, 2, then multiples of 5
MILESTONE_YEARS = [1, 2, 5, 10, 15, 20, 25, 30]

# Pick the best year for a memory from years that have posts on today's date
def pick_memory_year(years_with_posts, current_year):
	best = None
	best_milestone = -1
	for year in years_with_posts:
		diff = current_year - year
		if diff <= 0:
			continue
		# Check if this is a milestone year
		milestone = -1
		for m in MILESTONE_YEARS:
			if diff == m:
				milestone = m
				break
		if milestone > best_milestone:
			best_milestone = milestone
			best = year
		elif milestone == best_milestone and (best == None or year > best):
			# Same milestone tier — prefer more recent year
			best = year
	return best

# Pick the best post from candidates for a memory
def pick_memory_post(posts, feed_id):
	if not posts:
		return None
	best = posts[0]
	best_has_att = len(attachment_list(best["id"], feed_id)) > 0
	for i in range(1, len(posts)):
		p = posts[i]
		p_has_att = len(attachment_list(p["id"], feed_id)) > 0
		# Prefer posts with attachments
		if p_has_att and not best_has_att:
			best = p
			best_has_att = True
			continue
		if best_has_att and not p_has_att:
			continue
		# Tie-break by highest reaction score
		p_score = p.get("up", 0) - p.get("down", 0)
		best_score = best.get("up", 0) - best.get("down", 0)
		if p_score > best_score:
			best = p
			best_has_att = p_has_att
			continue
		if p_score < best_score:
			continue
		# Final tie-break: first post of the day (lowest created)
		if p["created"] < best["created"]:
			best = p
			best_has_att = p_has_att
	return best

# memories_due(source) -> bool: the Memories source has not been checked yet
# on the user's today.
def memories_due(source):
	return source["fetched"] == 0 or local_date(source["fetched"]) != local_date(mochi.time.now())

# memories_check(feed_id): today's memory for the feed, when it has a Memories
# source not yet checked today.
def memories_check(feed_id):
	source = mochi.db.row("select id, feed, fetched from sources where feed=? and type='feed/memories'", feed_id)
	if source and memories_due(source):
		check_memories(feed_id, source["id"])

# memories_check_owned(): memories_check for every feed the user owns, as All
# feeds is opened.
def memories_check_owned():
	owned = owned_set()
	for source in mochi.db.rows("select id, feed, fetched from sources where type='feed/memories'") or []:
		if source["feed"] in owned and memories_due(source):
			check_memories(source["feed"], source["id"])

# Check and generate a memory post for a feed: a post of its own from an
# earlier year on the user's local month and day.
def check_memories(feed_id, source_id):
	now = mochi.time.now()

	# The check is recorded whether or not a memory comes of it, so the feed is
	# not read again until the user's tomorrow.
	mochi.db.execute("update sources set fetched=? where id=?", now, source_id)

	today = local_date(now)
	if len(today) != 10:
		return
	current_year = int(today[:4])
	today_mmdd = today[5:7] + today[8:10]

	# Candidates are read by their stored UTC day and kept by their local one.
	days = memory_days(today)
	places = ", ".join(["?" for _ in days])
	candidates = mochi.db.rows("select p.* from posts p where p.feed=? and p.mmdd in (" + places + ") and not exists (select 1 from source_posts sp where sp.post=p.id) order by p.created", feed_id, *days)

	if not candidates:
		return

	# Group by the year of the user's local date, before this one
	years = {}
	for p in candidates:
		date = local_date(p["created"])
		if len(date) != 10 or date[5:7] + date[8:10] != today_mmdd:
			continue
		y = int(date[:4])
		if y > 0 and y < current_year:
			if y not in years:
				years[y] = []
			years[y].append(p)

	if not years:
		return

	# Pick the best year
	best_year = pick_memory_year(list(years.keys()), current_year)
	if not best_year:
		return

	# Pick the best post from that year
	post = pick_memory_post(years[best_year], feed_id)
	if not post:
		return

	# Dedup check: one memory per original post per calendar year
	dedup_guid = "memory:" + post["id"] + ":" + str(current_year)
	if mochi.db.exists("select 1 from source_posts where source=? and guid=?", source_id, dedup_guid):
		return

	# Create the memory post
	years_ago = current_year - best_year
	data = json.encode({"memory": {"year": best_year, "years_ago": years_ago}})

	memory_id = mochi.uid()
	mochi.db.execute("insert into posts (id, feed, body, data, format, created, updated, mmdd) values (?, ?, ?, ?, 'markdown', ?, ?, ?)",
		memory_id, feed_id, post["body"], data, now, now, compute_mmdd(now))
	mochi.db.execute("insert into source_posts (source, post, guid) values (?, ?, ?) on conflict do nothing",
		source_id, memory_id, dedup_guid)
	winner = mochi.db.row("select post from source_posts where source=? and guid=?", source_id, dedup_guid)
	if not winner or winner["post"] != memory_id:
		mochi.log.debug("check_memories: lost race on (source, guid); cleaning up orphan post source=" + source_id + " guid=" + dedup_guid)
		mochi.db.execute("delete from posts where id=?", memory_id)
		mochi.db.execute("delete from follows where post=?", memory_id)
		return

	set_feed_updated(feed_id)
	broadcast_websocket(feed_id, {"type": "post/create", "feed": feed_id, "post": memory_id})

# ACTIONS

# The tile source every map in the app renders. An operator sets it through
# the map tile system settings; the OpenStreetMap default needs no key.
def map_tiles():
    return {
        "url": mochi.setting.get("map_tile_url"),
        "attribution": mochi.setting.get("map_tile_attribution"),
    }

# Information endpoint for class context - returns list of feeds
def action_info_class(a):
    user_id = a.user.identity.id if a.user else None

    if user_id:
        # Return feeds the user owns or is subscribed to
        # Strategy: Start with subscribed feeds (from subscribers table), then add owned feeds

        feeds = get_user_feeds(user_id)
        # Every app open re-establishes the user's RSS polls and watchdog, so
        # schedule rows lost to a scheduler cutover come back without a visit
        # to each feed.
        ensure_polls()
    else:
        feeds = []

    has_ai = resolve_ai_account(0) != "" if user_id else False
    settings = mochi.db.row("select sort from settings where id=1") or {"sort": ""}

    return {"data": {"entity": False, "feeds": feeds, "user_id": user_id, "hasAi": has_ai, "settings": settings, "tiles": map_tiles(), "websocket": websocket_key}}

# Info endpoint for entity context - returns feed info with permissions
def action_info_entity(a):
    feed = get_feed(a)
    if not feed:
        a.error.label(404, "errors.feed_not_found")
        return

    user_id = a.user.identity.id if a.user else None
    feed_entity_id = feed.get("id")

    if not check_access(a, feed["id"], "view"):
        a.error.label(403, "errors.access_denied")
        return

    # a.owner: core answers for the routed entity against the AUTHENTICATED
    # caller. owned() resolved through mochi.entity.get, and an anonymous request
    # to a public action runs as the entity owner - so a stranger reading this
    # public route was told they owned it.
    is_owner = a.owner
    # Project before adding anything: the row came from `select *`, so it still
    # carries the owner's AI prompts, AI account, read watermark and server.
    feed = feed_visible(feed, is_owner)
    feed["fingerprint"] = mochi.entity.fingerprint(feed_entity_id)
    feed["owner"] = 1 if is_owner else 0
    if not is_owner:
        feed["isSubscribed"] = is_user_subscribed(user_id, feed_entity_id) if user_id else False

    # Re-establish this feed's poll and the daily watchdog. The schedule rows
    # can be lost (a scheduler cutover, a purge), and the owner's visit is the
    # earliest moment to notice; the watchdog alone would wait a day.
    if is_owner and user_id:
        ensure_feed_poll(feed_entity_id)
        ensure_sources_watchdog()

    # Today's memory, when the feed has a Memories source not yet checked today
    if is_owner and user_id:
        memories_check(feed_entity_id)

    # Determine permissions for current user
    can_manage = check_access(a, feed_entity_id, "manage") if a.user else False
    permissions = {
        "view": True,
        "react": can_manage or check_access(a, feed_entity_id, "react") or check_access(a, feed_entity_id, "comment"),
        "comment": can_manage or check_access(a, feed_entity_id, "comment"),
        "manage": can_manage,
    } if a.user else {"view": True, "react": False, "comment": False, "manage": False}

    # Render banner markdown to HTML
    banner = feed.get("banner", "")
    if banner:
        feed["banner_html"] = mochi.text.markdown(banner)

    raw = mochi.entity.fingerprint(feed_entity_id)
    fp = raw[:3] + "-" + raw[3:6] + "-" + raw[6:]

    # The hosted accounts the feed publishes to, for the follow control a
    # visitor from another network uses (phase 15): public, as the feed is.
    if feed.get("privacy", "public") == "public":
        feed["accounts"] = follow_accounts(feed_entity_id)

    return {"data": {
        "entity": True,
        "feed": feed,
        "permissions": permissions,
        "fingerprint": fp,
        "user_id": user_id,
        "tiles": map_tiles()
    }}

# Attachment routes are public so anonymous viewers can load a public feed's
# files. attachment_serve does no access check, so serve_attachment is the gate:
# view access on a.user, and the attachment bound to a post or comment in this
# feed.
def action_attachment(a):
	serve_attachment(a, "")

def action_attachment_thumbnail(a):
	serve_attachment(a, "thumbnail")

def action_attachment_preview(a):
	serve_attachment(a, "preview")

def action_attachment_medium(a):
	serve_attachment(a, "medium")

def serve_attachment(a, variant):
	feed_id = a.input("feed")
	attachment = a.input("id")

	# The :feed route param may be an entity id or a 9-char fingerprint, so
	# match either (feed_find). feed_row is None for feeds we don't hold
	# locally. Compare against the canonical id, not the raw param.
	feed_row = feed_find(feed_id)
	if not feed_row:
		# A feed we don't hold: the viewer browsed it through its owner
		# (view_remote), so its attachments come from the owner the same way,
		# and the owner's event_attachment_fetch decides the viewer's access.
		if mochi.text.valid(feed_id, "fingerprint"):
			feed_id = resolve_feed_id(feed_id)
		if not mochi.text.valid(feed_id, "entity"):
			a.error.label(404, "errors.attachment_not_found")
			return
		attachment_relay(a, feed_id, attachment, variant=variant)
		return
	feed = feed_row.get("id")

	# Same view gate as action_view, for owned feeds and replicas. Never gate on
	# the privacy column (subscribe never writes it) and never defer to the owning
	# server - once bytes are cached locally core serves them from disk without
	# consulting it.
	if not check_access(a, feed, "view"):
		a.error.label(403, "errors.feed_is_private")
		return

	# The library serves the bytes with no access check of its own, so this gate
	# and the binding both run. Bind the attachment to a post or a comment in
	# THIS feed, so one feed's attachment can't be fetched through another feed's
	# route, and one the caller may see: a followers-only post's files are for
	# the owner and the subscribers (post_viewable). A post copied in from a
	# feed/posts source keeps its attachments under the SOURCE post's id, which
	# post_viewable finds through this feed's own source_posts.
	viewer = a.user.identity.id if a.user else None
	subscribed = viewer_subscribed(viewer, feed, True)
	def bound(obj, kind):
		return post_viewable(feed, obj, kind, viewer, subscribed)
	# Only the real, authenticated owner adopts legacy remote-provenance rows on
	# first serve. An anonymous request to this public route runs as the entity
	# owner, so mochi.entity.get(feed) is truthy for it too - gate on a.user so a
	# commenter's upload is not pulled in as the owner's (#313). Replicas cache.
	attachment_serve(a, attachment, feed, variant=variant, member=bound,
		adopt=bool(a.user and mochi.entity.get(feed)))

def action_view(a):
	feed_id = a.input("feed")
	user_id = a.user.identity.id if a.user else None
	server = a.input("server")

	# Get local feed data if available
	feed_data = None
	if type(feed_id) == type("") and (mochi.text.valid(feed_id, "entity") or mochi.text.valid(feed_id, "fingerprint")):
		feed_data = feed_by_id(user_id, feed_id)

	# Determine if we need to fetch remotely
	# Remote only for feeds we don't have locally (not subscribed and not owned)
	is_remote = False
	if feed_id and not feed_data:
		is_remote = True

	# For remote feeds, fetch via P2P - unless the caller asks only for a feed
	# held here. The web client asks by the identifier in its address before it
	# knows where the feed is, and a feed held elsewhere must not become a
	# request to another server.
	if is_remote and feed_id:
		if a.input("local") == "1":
			a.error.label(404, "errors.feed_not_found")
			return
		return view_remote(a, user_id, feed_id, server)

	# Local feed handling
	if user_id == None and feed_data == None:
		a.error.label(404, "errors.no_feed_specified")
		return

	# Check access to specific feed
	if feed_data:
		if not check_access(a, feed_data["id"], "view"):
			a.error.label(403, "errors.feed_is_private")
			return
		# Re-establish with the owner if this subscription has gone idle, and
		# fill one still filling.
		maybe_resubscribe(a, feed_data["id"])
		maybe_fill(a, feed_data["id"])

	post_id = a.input("post")

	# Pagination parameters
	limit_str = a.input("limit")
	offset_str = a.input("offset")
	sort = a.input("sort") or "new"
	tags = a.inputs("tag")
	# Read state is the storage account's: an anonymous request runs on the
	# owner's storage, so filtering on it would answer which posts the owner
	# has read. A signed-in caller always has their own (feeds has no site
	# actions).
	unread = a.input("unread") == "1" and user_id != None
	limit = 20
	if limit_str and mochi.text.valid(limit_str, "natural"):
		limit = min(int(limit_str), 100)
	offset = 0
	if offset_str and decimal(offset_str):
		offset = int(offset_str)
	relevance_sort = sort in ("relevant", "ai", "interests") and user_id

	# Where this page resumes, and the order it resumes in. A relevance sort
	# resumes at a position as a scored one does; a client that predates its
	# cursor sends the offset, with no moment the list began.
	scored = page_scored(sort)
	positioned = page_positioned(sort, relevance_sort)
	cursor = page_cursor(a.input("cursor"), a.input("before"), positioned)
	if cursor == False:
		a.error.label(400, "errors.invalid_data")
		return
	if relevance_sort and not cursor and offset > 0:
		cursor = {"position": offset, "started": 0}

	# The first page of All feeds does for every feed it lists what opening
	# that feed does, so a reader who only reads All feeds misses nothing.
	if not feed_data and user_id and not post_id and not cursor and offset == 0:
		aggregate_upkeep(a, user_id)

	position = cursor["position"] if positioned and cursor else 0
	started = cursor["started"] if positioned and cursor and cursor["started"] > 0 else mochi.time.now()
	page_filter, page_args = page_where(cursor)
	page_filter_p, _ = page_where(cursor, "p.")
	order_by = get_post_order(sort, "", started)
	order_p = get_post_order(sort, "p.", started)

	# Build unread filter snippets. A later page of a scored or relevance list
	# keeps the posts read since it began: they count toward its position.
	unread_filter = ""
	unread_filter_p = ""
	if unread:
		since = positioned and cursor
		unread_filter = " and (read = 0" + (" or read>=" + str(started) if since else "") + ") and created > coalesce((select f2.read from feeds f2 where f2.id=feed), 0)"
		unread_filter_p = " and (p.read = 0" + (" or p.read>=" + str(started) if since else "") + ") and p.created > coalesce((select read from feeds f2 where f2.id = p.feed), 0)"

	# What the viewer may see (phase 17): a followers-only post for the owner
	# and the subscribers, and nothing a keyword filter of theirs hides. The
	# listing across every subscribed feed is a subscriber's by construction.
	subscribed = bool(feed_data) and (is_feed_owner(user_id, feed_data) or bool(user_id and is_user_subscribed(user_id, feed_data["id"])))
	hidden_filter = (visibility_sql("", user_id, subscribed) if feed_data else "") + filters_sql("", "feed")
	hidden_filter_p = (visibility_sql("p.", user_id, subscribed) if feed_data else "") + filters_sql("p.", "p.feed")

	# SQL expression for effective relevance score (pre-computed interest score × novelty × time decay).
	# The decay is reckoned at the moment the list began, so its order holds
	# from page to page.
	now_ts = started
	score_expr = "coalesce(ps.score, 0) * (p.novelty / 100.0) * (24.0 / ((" + str(now_ts) + " - p.created) / 3600.0 + 24.0))"

	# The tags a list is filtered by: a post carries every one of them. Asked
	# for with none valid, the list is empty. Each is counted once, as a post
	# carries a label once.
	valid_tags = []
	for t in tags:
		vt = filter_tag(t)
		if vt and vt not in valid_tags:
			valid_tags.append(vt)
	tag_filter = ""
	if valid_tags:
		tag_filter = " and (select count(*) from tags t where t.object = p.id and lower(t.label) in (" + ", ".join(["?" for _ in valid_tags]) + ")) = " + str(len(valid_tags))

	if post_id:
		# Under a feed's address, a post of that feed alone: the answer's feed,
		# permissions and owner describe it. The class-level -/posts route,
		# with no feed in the address, finds the post's feed by the post.
		if feed_data:
			post_feed = mochi.db.row("select feed, visibility from posts where id=? and feed=?", post_id, feed_data["id"])
			if not post_feed:
				a.error.label(404, "errors.post_not_found")
				return
		else:
			post_feed = mochi.db.row("select feed, visibility from posts where id=?", post_id)
		if post_feed:
			pf_data = feed_by_id(user_id, post_feed["feed"])
			if not pf_data or not check_access(a, pf_data["id"], "view"):
				a.error.label(403, "errors.not_allowed_view_post")
				return
			if not post_visible(post_feed, user_id, is_feed_owner(user_id, pf_data) or bool(user_id and is_user_subscribed(user_id, pf_data["id"]))):
				a.error.label(403, "errors.not_allowed_view_post")
				return
		posts = mochi.db.rows("select * from posts where id=? and feed=?", post_id, post_feed["feed"]) if post_feed else []
	elif len(tags) > 0 and not tag_filter:
		# Tags asked for, none of them valid
		posts = []
	elif relevance_sort and feed_data:
		# Relevance sort for a single feed, tagged or not
		posts = mochi.db.rows(
			"select p.*, " + score_expr + " as effective_score from posts p left join post_scores ps on p.id = ps.post and ps.viewer = ? where p.feed = ?" + tag_filter + unread_filter_p + hidden_filter_p + page_filter_p + " order by effective_score desc, p.created desc, p.id desc limit ? offset ?",
			[user_id, feed_data["id"]] + valid_tags + page_args + [limit + 1, position])
	elif relevance_sort and not feed_data:
		# Relevance sort across all subscribed feeds, tagged or not
		posts = mochi.db.rows(
			"select p.*, " + score_expr + " as effective_score from posts p inner join subscribers s on p.feed = s.feed left join post_scores ps on p.id = ps.post and ps.viewer = ? where s.id = ?" + tag_filter + unread_filter_p + hidden_filter_p + page_filter_p + " order by effective_score desc, p.created desc, p.id desc limit ? offset ?",
			[user_id, user_id] + valid_tags + page_args + [limit + 1, position])
	elif feed_data and tag_filter:
		# Tag filter without relevance sort
		posts = mochi.db.rows("select p.* from posts p where p.feed=?" + tag_filter + unread_filter_p + hidden_filter_p + page_filter_p + " order by " + order_p + " limit ? offset ?", [feed_data["id"]] + valid_tags + page_args + [limit + 1, position])
	elif feed_data:
		posts = mochi.db.rows("select * from posts where feed=?" + unread_filter + hidden_filter + page_filter + " order by " + order_by + " limit ? offset ?", [feed_data["id"]] + page_args + [limit + 1, position])
	elif tag_filter:
		# All subscribed feeds, tagged, without relevance sort
		posts = mochi.db.rows("select p.* from posts p inner join subscribers s on p.feed = s.feed where s.id = ?" + tag_filter + unread_filter_p + hidden_filter_p + page_filter_p + " order by " + order_p + " limit ? offset ?", [user_id] + valid_tags + page_args + [limit + 1, position])
	else:
		# All subscribed feeds without relevance sort. The subscription as a
		# filter, not a join: a join starts from the subscriber rows and sorts
		# every post of every subscribed feed to return a page. Newest first and
		# unfiltered, + keeps the feed indexes out of it, so the query walks
		# posts_created and stops once the page is full; the unread filter and the
		# score orders are quicker from the feed indexes, which find a feed's
		# unread posts or its whole set directly.
		walk = "+" if not scored and not unread_filter_p else ""
		posts = mochi.db.rows("select p.* from posts p where " + walk + "p.feed in (select feed from subscribers where id=?)" + unread_filter_p + hidden_filter_p + page_filter_p + " order by " + order_p + " limit ? offset ?", [user_id] + page_args + [limit + 1, position])

	# The rows came from `select *`: the read column is the storage account's
	# own state, which an anonymous caller is not.
	posts = [post_projected(p, user_id != None) for p in posts]

	# Check if there are more posts
	has_more = len(posts) > limit
	if has_more:
		posts = posts[:limit]

	# Compute next cursor/offset. nextCursor is what a client that predates
	# cursor sends back as before; cursor is the page's exact place.
	next_cursor = None
	page = None
	if has_more and len(posts) > 0:
		next_cursor, page = page_next(posts, positioned, position, started, limit)

	# For relevance sorts, compute match info and apply AI rerank if needed.
	# Also check if pre-computed scores are stale (interests changed since last scoring).
	matches_info = []
	if relevance_sort:
		matches_info = compute_match_info(posts)
		if sort in ("ai", "relevant"):
			posts = ai_rerank(list(posts))

		# Staleness check: rescore displayed posts inline and schedule background refresh for the rest
		all_interests = mochi.interests.list()
		max_interest_updated = 0
		for i in all_interests:
			u = i.get("updated", 0)
			if u > max_interest_updated:
				max_interest_updated = u
		if max_interest_updated > 0:
			min_row = mochi.db.row("select min(computed) as mc from post_scores where viewer=?", user_id)
			mc = min_row["mc"] if min_row and min_row["mc"] else 0
			if max_interest_updated > mc:
				# Rescore displayed posts inline so this page reflects updated interests
				stale_ids = []
				for p in posts:
					ps_row = mochi.db.row("select computed from post_scores where post=? and viewer=?", p["id"], user_id)
					if not ps_row or ps_row["computed"] < max_interest_updated:
						stale_ids.append(p["id"])
				if stale_ids:
					score_posts_for_viewer(stale_ids, user_id)
					posts = list(posts)
					for p in posts:
						score_row = mochi.db.row("select score from post_scores where post=? and viewer=?", p["id"], user_id)
						s = score_row["score"] if score_row else 0
						novelty = p.get("novelty", 100) / 100.0
						age_hours = (now_ts - p["created"]) / 3600.0
						p["effective_score"] = s * novelty * (24.0 / (age_hours + 24.0))
					def score_sort_key(p):
						return (-p.get("effective_score", 0), -p.get("created", 0))
					posts = sorted(posts, key=score_sort_key)
				# Schedule background refresh for remaining stale scores
				mochi.schedule.after("schedule_scores_refresh", {"viewer": user_id}, 0)

	interest_map = get_interest_map() if user_id else {}

	# Four of the per-post lookups below were a query EACH, so a 50-post page
	# cost 200 round trips for data that four whole-page queries answer. The
	# lists are already bounded by the page limit, so the IN clauses are too.
	post_ids = [p["id"] for p in posts]
	placeholders = ", ".join(["?" for _ in post_ids])

	feed_names = {}
	if posts:
		feed_ids = {}
		for p in posts:
			feed_ids[p["feed"]] = True
		feed_places = ", ".join(["?" for _ in feed_ids])
		for row in mochi.db.rows("select id, name from feeds where id in (" + feed_places + ")", *feed_ids.keys()) or []:
			feed_names[row["id"]] = row["name"]

	tags_by_post = {}
	reactions_by_post = {}
	mine_by_post = {}
	sources_by_post = {}
	copies_by_post = copies_by_posts([p["id"] for p in posts])
	publishing_by_post = publishing_by_posts([p["id"] for p in posts]) if user_id else {}
	if post_ids:
		for row in mochi.db.rows("select object, id, label, qid, source, relevance from tags where object in (" + placeholders + ")", *post_ids) or []:
			tags_by_post.setdefault(row["object"], []).append(row)
		for row in mochi.db.rows("select " + REACTION_COLUMNS + " from reactions where comment='' and reaction!='' and post in (" + placeholders + ")", *post_ids) or []:
			if user_id and row["subscriber"] == user_id:
				mine_by_post[row["post"]] = row["reaction"]
			else:
				reactions_by_post.setdefault(row["post"], []).append(row)
		for row in mochi.db.rows("select sp.post, s.name, s.url, s.type from source_posts sp join sources s on sp.source = s.id where sp.post in (" + placeholders + ")", *post_ids) or []:
			sources_by_post[row["post"]] = row

	# Aggregate view ("All feeds") spans many feeds, so per-feed access is stamped
	# on each post below; the single-feed path emits one `permissions` object
	# instead. Without this the client had no per-feed signal and granted
	# react/comment on every subscribed feed, including one the owner has denied
	# (#152). Access is resolved once per distinct feed on the page.
	aggregate_permissions = {}
	if not feed_data:
		for p in posts:
			fid = p["feed"]
			if fid not in aggregate_permissions:
				can_manage = check_access(a, fid, "manage")
				aggregate_permissions[fid] = {
					"view": can_manage or check_access(a, fid, "view"),
					"react": can_manage or check_access(a, fid, "react"),
					"comment": can_manage or check_access(a, fid, "comment"),
					"manage": can_manage,
				}

	# The feeds the signed-in caller owns: an anonymous request runs on the
	# owner's storage, so ownership is the signed-in user's alone.
	owned_ids = owned_set() if user_id else {}
	for i in range(len(posts)):
		if posts[i]["feed"] in feed_names:
			posts[i]["feed_fingerprint"] = mochi.entity.fingerprint(posts[i]["feed"])
			posts[i]["feed_name"] = feed_names[posts[i]["feed"]]

		if not feed_data:
			posts[i]["permissions"] = aggregate_permissions.get(posts[i]["feed"], {"view": True, "react": False, "comment": False, "manage": False})

		posts[i]["attachments"] = post_attachments(posts[i]["id"], posts[i]["feed"])

		# Parse extended data if present
		posts[i]["data"] = post_data_read(posts[i].get("data"))

		posts[i]["my_reaction"] = mine_by_post.get(posts[i]["id"], "") if user_id else ""
		posts[i]["reactions"] = reactions_by_post.get(posts[i]["id"], [])
		posts[i]["comments"] = feed_comments(user_id, posts[i])

		# Add source attribution if post came from a source. The source's
		# address as its owner entered it (a web feed's may carry a key or a
		# password) goes to the feed's signed-in owner alone; others have the
		# item's own link in data.rss.
		source_post = sources_by_post.get(posts[i]["id"])
		if source_post:
			posts[i]["source"] = {"name": source_post["name"], "url": source_post["url"] if owned_ids.get(posts[i]["feed"]) else "", "type": source_post["type"]}
		elif posts[i]["data"].get("rss", {}).get("source"):
			rss = posts[i]["data"]["rss"]
			posts[i]["source"] = {"name": rss["source"], "url": rss.get("link", ""), "type": "rss"}
		posts[i]["copies"] = copies_by_post.get(posts[i]["id"], [])
		# Where its copies on other networks stand, for the writer alone.
		if owned_ids.get(posts[i]["feed"]) and publishing_by_post.get(posts[i]["id"]):
			posts[i]["publishing"] = publishing_by_post[posts[i]["id"]]
		# The viewer's own vote in the post's poll (phase 17).
		if user_id and posts[i]["data"].get("poll"):
			posts[i]["voted"] = [row["option"] for row in mochi.db.rows("select option from votes where post=? and voter=? order by option", posts[i]["id"], user_id)]

		# Add tags
		posts[i]["tags"] = enrich_tags(tags_by_post.get(posts[i]["id"], []), interest_map)

		# Render markdown for markdown-format posts
		if posts[i].get("format", "markdown") == "markdown":
			posts[i]["body_markdown"] = mochi.text.markdown(posts[i]["body"])

		# For RSS posts with HTML content, use as rendered body
		rss = posts[i]["data"].get("rss")
		if rss and rss.get("html"):
			posts[i]["body_markdown"] = rss["html"]

	is_owner = is_feed_owner(user_id, feed_data)

	# Add isSubscribed and fingerprint fields
	if feed_data:
		feed_entity_id = feed_data.get("id")
		feed_data["fingerprint"] = mochi.entity.fingerprint(feed_entity_id)
		feed_data["owner"] = 1 if is_owner else 0
		if is_owner:
			feed_data["isSubscribed"] = False
		elif user_id and feed_entity_id:
			feed_data["isSubscribed"] = is_user_subscribed(user_id, feed_entity_id)
		else:
			feed_data["isSubscribed"] = False
		# Render banner markdown to HTML
		banner = feed_data.get("banner", "")
		if banner:
			feed_data["banner_html"] = mochi.text.markdown(banner)

	# Determine permissions for current user
	permissions = None
	if feed_data and user_id:
		feed_entity_id = feed_data.get("id")
		can_manage = check_access(a, feed_entity_id, "manage") or is_owner
		# The rules alone: a public feed's + grant admits everyone, a subscriber
		# is admitted by check_access, and a deny written for either is honoured
		# instead of being overridden here.
		can_react = can_manage or check_access(a, feed_entity_id, "react")
		can_comment = can_manage or check_access(a, feed_entity_id, "comment")
		
		permissions = {
			"view": True,
			"react": can_react,
			"comment": can_comment,
			"manage": can_manage,
		}
	
	# Today's memory, when the feed has a Memories source not yet checked today
	if feed_data and is_owner and user_id:
		memories_check(feed_data["id"])

	# Ensure poll schedule and watchdog exist when owner views their feed
	if feed_data and is_owner and user_id:
		ensure_feed_poll(feed_data["id"])
		ensure_sources_watchdog()

	# Ensure feed_data.name is populated - if empty, try the database
	if feed_data and feed_data.get("id"):
		feed_entity_id = feed_data.get("id")
		if not feed_data.get("name") or feed_data.get("name") == "":
			feed_with_name = mochi.db.row("select name from feeds where id=?", feed_entity_id)
			if feed_with_name and feed_with_name.get("name"):
				feed_data["name"] = feed_with_name.get("name")

	# Clean up internal scoring fields
	for p in posts:
		if "_score" in p:
			p["score"] = p.pop("_score")
		if "effective_score" in p:
			p.pop("effective_score")

	has_ai = resolve_ai_account(0) != "" if user_id else False

	# Project last: feed_data came from `select *` and the AI reranking and
	# polling above genuinely need the owner-only columns, but the response is
	# read by anyone who can view the feed.
	feed_public = feed_visible(feed_data, is_owner)
	if feed_public != None:
		for field in ["fingerprint", "owner", "isSubscribed", "banner_html"]:
			if field in feed_data:
				feed_public[field] = feed_data[field]

	# The single-post view says whether the signed-in reader follows the post;
	# an anonymous reader runs as the owner, whose follows are theirs alone.
	if post_id and user_id:
		for p in posts:
			p["following"] = followed(p.get("feed", ""), p["id"])

	result = {
		"data": {
			"feed": feed_public,
			"posts": posts,
			"owner": is_owner,
			"user": user_id,
			"hasMore": has_more,
			"nextCursor": next_cursor,
			"cursor": page,
			"permissions": permissions,
			"hasAi": has_ai,
		}
	}

	# Add hint if relevance sort was requested but no interests exist
	if sort in ("relevant", "ai", "interests") and not matches_info:
		result["data"]["relevantFallback"] = True

	return result

# A remote feed's attachment rows carry url / thumbnail_url / preview_url built
# for its own routes, and the clients fetch a url they are given before one
# they build: on the phone that request carries the session and the token of
# whatever app the path names. So every attachments list in a remote answer
# loses them, and the client builds the address from the id and this app's own
# route. That address is only as safe as the id in it, so an attachment whose
# id is not one, and a comment's anchor naming no attachment id, go too.
def strip_remote_urls(value):
	# A remote answer's arrays arrive as tuples (immutable), so this rebuilds
	# rather than mutating in place.
	kind = type(value)
	if kind == "dict":
		result = {}
		for key in value:
			item = value[key]
			if key == "attachments" and type(item) in ("list", "tuple"):
				cleaned = []
				for attachment in item:
					# Anything but a row with an id is no attachment.
					if type(attachment) != "dict" or not attachment_identifier(attachment.get("id")):
						continue
					cleaned.append({field: attachment[field] for field in attachment if field not in ("url", "thumbnail_url", "preview_url")})
				result[key] = cleaned
			elif key == "attachment" and type(item) == "string":
				result[key] = item if attachment_identifier(item) else ""
			else:
				result[key] = strip_remote_urls(item)
		return result
	if kind in ("list", "tuple"):
		return [strip_remote_urls(item) for item in value]
	return value

# Helper: Fetch posts from remote feed via P2P
def view_remote(a, user_id, feed_id, server):
	if not user_id:
		a.error.label(401, "errors.not_logged_in")
		return

	# Resolve feed_id to entity ID if it's a fingerprint
	if mochi.text.valid(feed_id, "fingerprint"):
		resolved_id = resolve_feed_id(feed_id)
		if resolved_id and mochi.text.valid(resolved_id, "entity"):
			feed_id = resolved_id
	
	# Resolve server URL to peer, or use directory lookup if no server
	peer = None
	if server:
		peer = mochi.remote.peer(server)
		if not peer:
			a.error.label(502, "errors.unable_to_connect")
			return
			
	# Forward relevant query parameters to remote
	params = {"feed": feed_id}
	post_id = a.input("post")
	if post_id:
		params["post"] = post_id
	limit_str = a.input("limit")
	if limit_str:
		params["limit"] = limit_str
	before_str = a.input("before")
	if before_str:
		params["before"] = before_str
	# The owner's own cursor, from its last page: an owner that predates it
	# sends none, and the client then pages by before.
	cursor = a.input("cursor")
	if cursor:
		params["cursor"] = cursor
	sort = a.input("sort")
	if sort:
		params["sort"] = sort
	tag = filter_tag(a.input("tag"))
	if tag:
		params["tag"] = tag

	# If no peer, mochi.remote.request will use directory lookup. The page is
	# asked for in parts, each bounded.
	response = view_gather(feed_id, params, peer)
	if response.get("error"):
		remote_error(a, response, 500)
		return

	# event_view answers with flat fields (name, fingerprint, privacy,
	# posts, ...). Tolerate a data/feed-wrapped shape for compatibility.
	remote_data = response.get("data", response)
	if type(remote_data) != "dict":
		remote_data = {}
	remote_feed = remote_data.get("feed", remote_data)
	if type(remote_feed) != "dict":
		remote_feed = remote_data

	feed_name = remote_feed.get("name", "")
	if type(feed_name) != "string":
		feed_name = ""
	feed_fingerprint = mochi.entity.fingerprint(feed_id) or remote_feed.get("fingerprint", "")
	feed_privacy = remote_feed.get("privacy", "public")
	remote_permissions = remote_data.get("permissions")
	# Every post is this feed's: the owner of a browsed feed answers for its
	# own posts alone, and cannot make one claim another feed (whose saved
	# copy a reader's refresh would then overwrite). Anything but a post is
	# left out.
	posts = []
	for post in strip_remote_urls(remote_data.get("posts", [])):
		if type(post) != "dict":
			continue
		post["feed"] = feed_id
		post["feed_name"] = feed_name
		post["feed_fingerprint"] = feed_fingerprint
		posts.append(post)

	return {
		"data": {
			"feed": {
				"id": feed_id,
				"name": feed_name,
				"fingerprint": feed_fingerprint,
				"privacy": feed_privacy,
				"owner": 0,
				"subscribers": remote_feed.get("subscribers", 0),
				"isSubscribed": False,
				"banner": remote_data.get("banner", remote_feed.get("banner", "")),
				"banner_html": remote_data.get("banner_html", remote_feed.get("banner_html", "")),
			},
			"posts": posts,
			"owner": False,
			"user": user_id,
			"hasMore": remote_data.get("hasMore", len(posts) > 20),
			"nextCursor": remote_data.get("nextCursor"),
			"cursor": remote_data.get("cursor") if type(remote_data.get("cursor")) == "string" else None,
			"permissions": remote_permissions
		}
	}

# Create a new feed
def action_create(a):
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return

    name = a.input("name")
    if not name or not mochi.text.valid(name, "name"):
        a.error.label(400, "errors.invalid_name")
        return

    privacy = a.input("privacy") or "public"
    if privacy not in ["public", "private"]:
        a.error.label(400, "errors.invalid_privacy")
        return

    entity = feed_create(a.user.identity.id, a.user.identity.name, name, privacy, a.input("memories") != "false")
    if not entity:
        a.error.label(500, "errors.failed_create_feed")
        return

    return {"data": {"id": entity, "fingerprint": mochi.entity.fingerprint(entity)}}

def feed_create(creator, creator_name, name, privacy, memories):
    """Create a feed for the creator given: the entity, its row, the creator
    as its first subscriber, its access and, unless declined, the memories
    source. Answers the entity id, or None when no entity could be made."""
    entity = mochi.entity.create("feed", name, privacy, "")
    if not entity:
        return None

    now = mochi.time.now()

    fp = mochi.entity.fingerprint(entity) or ""
    mochi.db.execute("insert into feeds (id, name, privacy, subscribers, updated, fingerprint) values (?, ?, ?, 1, ?, ?)",
        entity, name, privacy, now, fp)

    mochi.db.execute("insert into subscribers (feed, id, name) values (?, ?, ?)",
        entity, creator, creator_name)

    # Set up access control
    resource = "feed/" + entity
    if privacy == "public":
        # Public feeds: anyone can view, authenticated users can comment -
        # levels, as ceilings, the shape access/set and the privacy switch
        # write.
        access_ceiling("*", resource, "view", creator)
        access_ceiling("+", resource, "comment", creator)
    # Creator gets full access
    mochi.access.allow(creator, resource, "*", creator)

    if memories:
        mem_id = mochi.uid()
        mochi.db.execute("insert into sources (id, feed, type, url, name, base, max, interval, next, jitter, fetched) values (?, ?, 'feed/memories', '', ?, 0, 0, 0, 0, 0, 0)",
            mem_id, entity, mochi.app.label("source.memories.name"))

    return entity

# Service functions, for the login app's consent page (decision 42): the
# user's own feeds, a feed made to be a hosted account's home feed, and that
# feed deleted again when the sign-in it was made for does not go through. A
# service function runs as the calling user with no request, so the identity
# is read from the entities the user owns.

def service_identity():
    """The caller's person entity, or None."""
    for e in mochi.entity.owned():
        if e.get("class") == "person":
            return e
    return None

def function_list(context):
    """The caller's own feeds: id, name, privacy and fingerprint."""
    owned = owned_set()
    return [{"id": r["id"], "name": r["name"], "privacy": r["privacy"], "fingerprint": r["fingerprint"]}
        for r in mochi.db.rows("select id, name, privacy, fingerprint from feeds") if r["id"] in owned]

def function_create(context, name, privacy="public", account=""):
    """Make a feed for the caller, publishing to the account named alone, as
    a home feed made when an app signs in does (decision 42), or to nothing
    yet. Answers {id, name, fingerprint}, or None when it cannot."""
    if not name or not mochi.text.valid(name, "name") or privacy not in ["public", "private"]:
        return None
    identity = service_identity()
    if not identity:
        return None
    entity = feed_create(identity["id"], identity.get("name", ""), name, privacy, True)
    if not entity:
        return None
    if account and privacy == "public" and publish_account(account):
        publish_add(entity, account, mochi.time.now())
        ensure_account_jobs()
    return {"id": entity, "name": name, "fingerprint": mochi.entity.fingerprint(entity) or ""}

def function_delete(context, feed):
    """Delete a feed of the caller's own that nothing has used yet - no post,
    no subscriber but its owner - as the web page's delete does: what a page
    that made one for a step that then went no further removes. A used feed is
    deleted on its own page only, so an app holding feeds/write cannot take a
    person's feeds with their posts. Answers True, or False for a feed that is
    not the caller's or has been used."""
    if type(feed) != "string" or not mochi.text.valid(feed, "entity"):
        return False
    identity = service_identity()
    if not identity:
        return False
    feed_data = feed_find(feed)
    if not feed_data or not is_feed_owner(identity["id"], feed_data):
        return False
    if mochi.db.exists("select 1 from posts where feed=?", feed) or mochi.db.exists("select 1 from subscribers where feed=? and id!=?", feed, identity["id"]):
        return False
    feed_delete(feed, identity["id"])
    return True

def action_search(a): # feeds_search
	if not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return

	search = a.input("search")
	if not search:
		a.error.label(400, "errors.no_search_entered")
		return

	results = []

	# Check if search term is an entity ID (49-51 word characters)
	if mochi.text.valid(search, "entity"):
		entry = mochi.directory.get(search)
		if entry and entry.get("class") == "feed":
			results.append(entry)

	# Check if search term is a fingerprint (9 alphanumeric, with or without hyphens)
	fingerprint = search.replace("-", "")
	if mochi.text.valid(fingerprint, "fingerprint"):
		matches = mochi.directory.search("feed", "", False, fingerprint=fingerprint)
		for entry in matches:
			found = False
			for r in results:
				if r.get("id") == entry.get("id"):
					found = True
					break
			if not found:
				results.append(entry)

	# Check if search term is a URL (e.g., https://example.com/feeds/ENTITY_ID)
	if search.startswith("http://") or search.startswith("https://"):
		url = search
		if "/feeds/" in url:
			parts = url.split("/feeds/", 1)
			feed_path = parts[1]
			# Handle query parameter format: ?feed=ENTITY_ID
			if feed_path.startswith("?feed="):
				feed_id = feed_path[6:]
				if "&" in feed_id:
					feed_id = feed_id.split("&")[0]
				if "#" in feed_id:
					feed_id = feed_id.split("#")[0]
			else:
				# Path format: /feeds/ENTITY_ID or /feeds/ENTITY_ID/...
				feed_id = feed_path.split("/")[0] if "/" in feed_path else feed_path
				if "?" in feed_id:
					feed_id = feed_id.split("?")[0]
				if "#" in feed_id:
					feed_id = feed_id.split("#")[0]

			if mochi.text.valid(feed_id, "entity"):
				entry = mochi.directory.get(feed_id)
				if entry and entry.get("class") == "feed":
					# Avoid duplicates
					found = False
					for r in results:
						if r.get("id") == entry.get("id"):
							found = True
							break
					if not found:
						results.append(entry)
			# Try as fingerprint
			elif mochi.text.valid(feed_id, "fingerprint"):
				all_feeds = mochi.directory.search("feed", "", False, fingerprint=feed_id.replace("-", ""))
				for entry in all_feeds:
					entry_fp = entry.get("fingerprint", "").replace("-", "")
					if entry_fp == feed_id.replace("-", ""):
						found = False
						for r in results:
							if r.get("id") == entry.get("id"):
								found = True
								break
						if not found:
							results.append(entry)
						break

	# Also search by name
	name_results = mochi.directory.search("feed", search, False)
	for entry in name_results:
		# Avoid duplicates
		found = False
		for r in results:
			if r.get("id") == entry.get("id"):
				found = True
				break
		if not found:
			results.append(entry)

	return {"data": results}

# Read the user's BCP 47 language tag, or "en" if unset / anonymous
def user_language(a):
	if not a.user:
		return "en"
	preference = a.user.preference.get("language")
	if not preference:
		return "en"
	return str(preference).strip().lower()

# Get recommended feeds from the recommendations service
def action_recommendations(a):
	# Get user's existing feeds (owned or subscribed)
	existing_ids = set()
	feeds = mochi.db.rows("select id from feeds")
	for f in feeds:
		existing_ids.add(f["id"])
	subscribers = mochi.db.rows("select feed from subscribers")
	for s in subscribers:
		existing_ids.add(s["feed"])

	# Recommendations from the service, cached for an hour
	items = recommendation_list("feed", user_language(a))
	if items == None:
		return {"status": 500, "error": mochi.app.label("errors.recommendations_unavailable"), "data": {"feeds": []}}

	recommendations = []

	# Get the server location from the recommendations entity so subscribers can reach the feeds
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

	return {"data": {"feeds": recommendations}}

# Probe a remote feed by URL without subscribing
# remote_name(name, feed_id) -> the name a feed's owner answered with, when it
# is a valid name: else the directory's name for the feed, else its
# fingerprint. Checked as event_update checks a later rename, so the first
# name a subscriber stores is held to the same rule: no control characters or
# multi-kilobyte names, and a value of another type no longer fails the insert.
def remote_name(name, feed_id):
	if type(name) == "string" and mochi.text.valid(name, "name"):
		return name
	directory = mochi.directory.get(feed_id) if mochi.text.valid(feed_id, "entity") else None
	if directory and type(directory.get("name")) == "string" and mochi.text.valid(directory["name"], "name"):
		return directory["name"]
	return mochi.entity.fingerprint(feed_id) or feed_id

def action_probe(a):
	if not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	url = a.input("url")
	if not url:
		a.error.label(400, "errors.no_url_provided")
		return

	# An address that names no feed (a person's on another network, a page
	# that is not a feed's) is answered as a feed not found, as one that names
	# a feed no server holds is, so a client asks no more of the status.

	# mochi://<peer>/<entity> - a share link pins the owner's peer directly,
	# so a private feed (never directory-listed) resolves without a hostname.
	if url.startswith("mochi://"):
		rest = url[len("mochi://"):]
		if "/" not in rest:
			a.error.label(404, "errors.feed_not_found")
			return
		peer, path = rest.split("/", 1)
		feed_id = path.split("/")[0]
		if not peer or not mochi.text.valid(feed_id, "entity"):
			a.error.label(404, "errors.feed_not_found")
			return
		response = mochi.remote.request(feed_id, "feeds", "info", {"feed": feed_id}, peer)
		if response.get("error"):
			remote_error(a, response, 404)
			return
		return {"data": {
			"id": feed_id,
			"name": remote_name(response.get("name"), feed_id),
			"fingerprint": response.get("fingerprint", ""),
			"class": "feed",
			"peer": peer,  # subscribe uses the same peer for its initial sync
			"remote": True
		}}

	# Parse URL to extract server and feed ID
	# Expected formats:
	#   https://example.com/feeds/ENTITY_ID
	#   http://example.com/feeds/ENTITY_ID
	#   example.com/feeds/ENTITY_ID
	server = ""
	feed_id = ""
	protocol = "https://"

	# Extract and preserve protocol prefix
	if url.startswith("https://"):
		protocol = "https://"
		url = url[8:]
	elif url.startswith("http://"):
		protocol = "http://"
		url = url[7:]

	# Split by /feeds/ to get server and feed ID
	if "/feeds/" in url:
		parts = url.split("/feeds/", 1)
		server = protocol + parts[0]
		# Feed ID is everything after /feeds/ up to next / or end
		feed_path = parts[1]
		if "/" in feed_path:
			feed_id = feed_path.split("/")[0]
		else:
			feed_id = feed_path
	else:
		a.error.label(404, "errors.feed_not_found")
		return

	if not server or server == protocol:
		a.error.label(404, "errors.feed_not_found")
		return

	if not feed_id or (not mochi.text.valid(feed_id, "entity") and not mochi.text.valid(feed_id, "fingerprint")):
		a.error.label(404, "errors.feed_not_found")
		return

	peer = mochi.remote.peer(server)
	if not peer:
		a.error.label(502, "errors.unable_to_connect")
		return
	response = mochi.remote.request(feed_id, "feeds", "info", {"feed": feed_id}, peer)
	if response.get("error"):
		remote_error(a, response, 404)
		return

	# Return feed info as a directory-like entry
	return {"data": {
		"id": feed_id,
		"name": remote_name(response.get("name"), feed_id),
		"fingerprint": response.get("fingerprint", ""),
		"class": "feed",
		"server": server,  # Keep server URL for future subscriptions
		"remote": True
	}}

def action_post_new(a): # feeds_post_new
	if not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return

	feeds = mochi.db.rows("select * from feeds")
	if len(feeds) == 0:
		a.error.label(500, "errors.no_owned_feeds")
		return
	
	owned_feeds = []
	for feed in feeds:
		if owned(feed["id"]):
			owned_feeds.append(feed_visible(feed, True))
	
	return {
		"data": {
			"feeds": owned_feeds,
			"current": a.input("current")
		}
	}

# Helper: Validate place data structure. A form or a peer may send anything,
# and .get on anything but a dict would abort the handler.
def validate_place(place):
    if not place or type(place) != "dict":
        return False
    if type(place.get("name")) != "string" or not place.get("name") or not mochi.text.valid(place.get("name", ""), "line"):
        return False
    if place.get("lat") == None or place.get("lon") == None:
        return False
    return True

# Helper: Validate post data (checkin, travelling, etc.)
# Keep only http(s) links. RSS <link> elements and remote post data are
# third-party/attacker-controlled; a javascript:/data: URL rendered as an
# <a href> executes on click (XSS). Returns the url when safe, else "".
def safe_link(url):
    if not url or type(url) != "string":
        return ""
    scheme = url.strip().lower()
    if scheme.startswith("http://") or scheme.startswith("https://"):
        return url
    return ""

# Return post data with any unsafe rss link scheme blanked. Copies rather than
# mutating in place, since event content dicts may be frozen.
def sanitize_post_data(data):
    if not data or type(data) != "dict":
        return data
    out = data
    # Every reader calls .get on it, so anything but a dict would abort them.
    if data.get("rss") != None:
        out = dict(out)
        clean = sanitize_rss(data["rss"])
        if clean:
            out["rss"] = clean
        else:
            out.pop("rss")
    # Whether the post draws its place's map: it does unless its author turned
    # the map off, so a map that is not a bool is dropped.
    for key in ["checkin", "travelling"]:
        place = data.get(key)
        if type(place) == "dict" and "map" in place and type(place["map"]) != "bool":
            out = dict(out)
            out[key] = {field: place[field] for field in place if field != "map"}
    if data.get("quote") != None:
        out = dict(out)
        clean = sanitize_quote(data["quote"])
        if clean:
            out["quote"] = clean
        else:
            out.pop("quote")
    # The fields of a post from another network, and a poll (phase 17): each
    # kept in its known shape only, links made safe, text cut.
    for key, clean in [("poll", sanitize_poll), ("media", sanitize_media), ("person", sanitize_person), ("boost", sanitize_person), ("emoji", sanitize_emoji), ("record", sanitize_record)]:
        if data.get(key) != None:
            out = dict(out)
            value = clean(data[key])
            if value:
                out[key] = value
            else:
                out.pop(key)
    return out

# The fields a post's data.rss holds, each a string, as the web feed and
# account sources write them; origin is the item a listing site pointed to,
# with the same fields.
RSS_FIELDS = ["title", "link", "html", "image", "source", "shared"]

def sanitize_rss(rss):
    """A post's data.rss rebuilt from its known fields, with their types: link
    and image only as http(s) addresses, since a path would be taken by a
    client for one of its own addresses and fetched with the session, and a
    javascript: link executes on click. None where it is not a dict."""
    if type(rss) != "dict":
        return None
    out = {}
    for field in RSS_FIELDS:
        value = rss.get(field)
        if type(value) == "string":
            out[field] = safe_link(value) if field in ("link", "image") else value
    origin = rss.get("origin")
    if type(origin) == "dict":
        kept = {}
        for field in RSS_FIELDS:
            value = origin.get(field)
            if type(value) == "string":
                kept[field] = safe_link(value) if field in ("link", "image") else value
        out["origin"] = kept
    return out

def sanitize_record(record):
    """The Bluesky record a post came from, {uri, cid}, as a reply, like or
    boost of it needs (phase 19); None where it is not one."""
    if type(record) != "dict":
        return None
    uri, cid = str(record.get("uri", "") or ""), str(record.get("cid", "") or "")
    if not uri.startswith("at://") or len(uri) > 1000 or not cid or len(cid) > 200 or not cid.isalnum():
        return None
    return {"uri": uri, "cid": cid}

def validate_post_data(data):
    if not data:
        return True
    # sanitize_post_data guards its type; this must too. Every caller takes the
    # value from a peer or a form, and .get on anything but a dict aborts the
    # handler rather than refusing the input.
    if type(data) != "dict":
        return False
    if data.get("quote") != None and type(data["quote"]) != "dict":
        return False
    if data.get("checkin") and not validate_place(data["checkin"]):
        return False
    if data.get("travelling"):
        travelling = data["travelling"]
        if type(travelling) != "dict":
            return False
        if not travelling.get("origin") or not validate_place(travelling["origin"]):
            return False
        if not travelling.get("destination") or not validate_place(travelling["destination"]):
            return False
    for key in ["poll", "person", "boost"]:
        if data.get(key) != None and type(data[key]) != "dict":
            return False
    for key in ["media", "emoji"]:
        if data.get(key) != None and not listlike(data[key]):
            return False
    if data.get("poll") != None and not sanitize_poll(data["poll"]):
        return False
    return True

# === Post features (the federation plan, phase 17) ===
#
# What Mastodon expects of a post and feeds lacked: per-post visibility, a
# content warning and the sensitive flag, a poll, a pin, the language, and
# for a post from another network its media, its author, who boosted it and
# the custom emoji its text names. The columns hold what is queried
# (visibility, warning, sensitive, pinned, language, remote); the rest rides
# in data. Each travels to Mochi subscribers as a field on the post events,
# which an older release ignores (decided 2026-10-07).

VISIBILITIES = ["public", "unlisted", "followers"]
WARNING_MAXIMUM = 500
POLL_OPTIONS_MINIMUM = 2
POLL_OPTIONS_MAXIMUM = 8
POLL_OPTION_MAXIMUM = 100
POLL_DURATION_MINIMUM = 300
POLL_DURATION_MAXIMUM = 7 * 86400
MEDIA_MAXIMUM = 8
EMOJI_MAXIMUM = 50

def language_tag(value):
    """A language tag from another network as a post carries it: the tag, or
    failing that its first two parts, or its language alone; empty for none."""
    value = str(value or "").lower()
    parts = value.split("-")
    for tag in [value, "-".join(parts[:2]), parts[0]]:
        if valid_language(tag):
            return tag
    return ""

def valid_language(value):
    """A language tag as a post carries it: a two or three letter language,
    with a region or script after a hyphen at most."""
    if type(value) != "string" or not value or len(value) > 12:
        return False
    parts = value.split("-")
    if len(parts) > 2 or not parts[0].isalpha() or len(parts[0]) < 2 or len(parts[0]) > 3:
        return False
    return len(parts) == 1 or (parts[1].isalnum() and len(parts[1]) >= 2 and len(parts[1]) <= 4)

def sanitize_poll(poll):
    """A poll as it is kept: its options with their counts, whether several
    may be chosen, when it closes and how many have voted. None where it is
    not a poll."""
    if type(poll) != "dict" or not listlike(poll.get("options")):
        return None
    options = []
    for raw in poll["options"]:
        if type(raw) == "string":
            raw = {"name": raw}
        if type(raw) != "dict":
            return None
        name = str(raw.get("name", "") or "").strip()
        if not name or not mochi.text.valid(name, "line"):
            return None
        options.append({"name": text_cut(name, POLL_OPTION_MAXIMUM), "votes": max(number(raw.get("votes", 0)), 0)})
    if len(options) < POLL_OPTIONS_MINIMUM or len(options) > POLL_OPTIONS_MAXIMUM:
        return None
    return {"options": options, "multiple": bool(poll.get("multiple")), "expires": max(number(poll.get("expires", 0)), 0), "voters": max(number(poll.get("voters", 0)), 0)}

def sanitize_media(media):
    """The media of a post on another network, by their addresses there."""
    if not listlike(media):
        return None
    out = []
    for raw in list(media)[:MEDIA_MAXIMUM]:
        if type(raw) != "dict":
            continue
        url = safe_link(str(raw.get("url", "") or ""))
        if not url:
            continue
        kind = str(raw.get("type", "") or "")
        if kind not in ("image", "video", "audio", "file"):
            kind = "file"
        item = {"url": url, "type": kind}
        name = str(raw.get("name", "") or "")
        if name:
            item["name"] = text_cut(name, 1500)
        blurhash = str(raw.get("blurhash", "") or "")
        if blurhash and len(blurhash) <= 100:
            item["blurhash"] = blurhash
        for key in ["width", "height"]:
            if number(raw.get(key, 0)) > 0:
                item[key] = number(raw[key])
        out.append(item)
    return out or None

def sanitize_person(person):
    """A person on another network as a post names them: their id, name,
    address, page and avatar."""
    if type(person) != "dict":
        return None
    out = {}
    for key in ["id", "address"]:
        value = str(person.get(key, "") or "")
        if value and len(value) <= 2048:
            out[key] = value
    name = str(person.get("name", "") or "")
    if name:
        out["name"] = text_cut(name, 200)
    for key in ["page", "avatar"]:
        value = safe_link(str(person.get(key, "") or ""))
        if value:
            out[key] = value
    return out if out.get("id") or out.get("name") else None

def sanitize_emoji(emoji):
    """The custom emoji a post's text names, each a shortcode and its picture."""
    if not listlike(emoji):
        return None
    out = []
    for raw in list(emoji)[:EMOJI_MAXIMUM]:
        if type(raw) != "dict":
            continue
        name = str(raw.get("name", "") or "").strip(":")
        url = safe_link(str(raw.get("url", "") or ""))
        # The address is written into an image tag in the post's text, so
        # nothing that can end an attribute or a tag passes: no quote, angle
        # bracket, space or control character.
        if not name or len(name) > 100 or not url or len(url) > 2000 or not mochi.text.valid(url, "(?i)^https?://[^\\s\\pZ\\pC\"'<>]+$") or not mochi.text.valid(name, "line"):
            continue
        out.append({"name": name, "url": url})
    return out or None

def post_features_input(a):
    """The features a post form carries, each absent when the form says
    nothing. Answers (features, poll, ok): the columns to write, the poll for
    the post's data, and whether the form was valid."""
    features = {}
    visibility = a.input("visibility")
    if visibility != None:
        if visibility not in VISIBILITIES:
            return None, None, False
        features["visibility"] = visibility
    warning = a.input("warning")
    if warning != None:
        warning = warning.strip()
        if warning and (not mochi.text.valid(warning, "line") or len(warning) > WARNING_MAXIMUM):
            return None, None, False
        features["warning"] = warning
    sensitive = a.input("sensitive")
    if sensitive != None:
        features["sensitive"] = 1 if sensitive in ("1", "true", "on") else 0
    language = a.input("language")
    if language != None:
        if language and not valid_language(language):
            return None, None, False
        features["language"] = language.lower()
    poll = None
    raw = a.input("poll")
    if raw:
        decoded = json.decode(raw, None)
        poll = sanitize_poll(decoded) if type(decoded) == "dict" else None
        if not poll:
            return None, None, False
        duration = number(decoded.get("duration", 0))
        if duration:
            if duration < POLL_DURATION_MINIMUM or duration > POLL_DURATION_MAXIMUM:
                return None, None, False
            poll["expires"] = mochi.time.now() + duration
        for option in poll["options"]:
            option["votes"] = 0
        poll["voters"] = 0
    return features, poll, True

def post_features_event(e):
    """The features a post event carries, validated; None for an event that
    carries an invalid one."""
    return post_features_read(e.content)

def post_features_read(get):
    """The features read through get (an event's content, or a dict's get),
    validated; None if one is invalid."""
    features = {}
    visibility = get("visibility")
    if visibility != None:
        if visibility not in VISIBILITIES:
            return None
        features["visibility"] = visibility
    warning = get("warning")
    if warning != None:
        if type(warning) != "string" or (warning and (not mochi.text.valid(warning, "line") or len(warning) > WARNING_MAXIMUM)):
            return None
        features["warning"] = warning
    sensitive = get("sensitive")
    if sensitive != None:
        features["sensitive"] = 1 if sensitive else 0
    language = get("language")
    if language != None:
        if type(language) != "string" or (language and not valid_language(language)):
            return None
        features["language"] = language.lower()
    pinned = get("pinned")
    if pinned != None:
        features["pinned"] = max(number(pinned), 0)
    return features

def features_sql(features):
    """The set clause and arguments writing features to a posts row."""
    if not features:
        return "", []
    return ", ".join([key + "=?" for key in features]), [features[key] for key in features]

def post_features(post):
    """A post's features as the network form and the client read them."""
    data = post.get("data")
    if type(data) == "string":
        data = json.decode(data, None) if data else None
    data = data if type(data) == "dict" else {}
    return {
        "visibility": post.get("visibility") or "public",
        "warning": post.get("warning") or "",
        "sensitive": bool(post.get("sensitive")),
        "pinned": number(post.get("pinned", 0)),
        "language": post.get("language") or "",
        "poll": data.get("poll"),
    }

def post_event_features(post):
    """A post's features as a post event carries them."""
    features = post_features(post)
    return {"visibility": features["visibility"], "warning": features["warning"], "sensitive": features["sensitive"], "language": features["language"], "pinned": features["pinned"]}

def post_visible(post, viewer, subscribed):
    """Whether a viewer may see a post of a feed they may view: a public or
    unlisted post always; a followers-only post when they are the owner or a
    subscriber."""
    if (post.get("visibility") or "public") != "followers":
        return True
    return bool(viewer) and subscribed

def viewer_subscribed(viewer, feed_id, local):
    """Whether viewer may see the feed's followers-only posts: a subscriber,
    or on a local request (local) its signed-in owner. Never on the storage
    account's word alone: an anonymous request runs on the owner's storage,
    and a peer's request on the owner's server is not the owner's."""
    if not viewer:
        return False
    if local and owned(feed_id):
        return True
    return mochi.db.exists("select 1 from subscribers where feed=? and id=?", feed_id, viewer)

def post_viewable(feed_id, object, kind, viewer, subscribed):
    """Whether viewer may see the post an object of the feed hangs off
    (post_visible): the post itself, a comment's post (kind "comment"), or a
    post copied in from a feed/posts source, whose attachments keep the
    source post's id; such a copy of a followers-only post, made before
    source_copy left them out, is shown to no one through the aggregating
    feed. False for an object that is none of these in the feed, so it binds
    the object to the feed too. The public by-id routes (attachments, tags,
    a post's link image, a commenter's assets) all ask it."""
    if type(object) != "string" or not object:
        return False
    if kind == "comment":
        comment = mochi.db.row("select post from comments where id=? and feed=?", object, feed_id)
        if not comment:
            return False
        object = comment["post"]
    post = mochi.db.row("select visibility from posts where id=? and feed=?", object, feed_id)
    if post:
        return post_visible(post, viewer, subscribed)
    copy = mochi.db.row("select p.visibility from source_posts sp join posts p on p.id=sp.post where sp.guid=? and p.feed=?", object, feed_id)
    if not copy or not post_visible(copy, viewer, subscribed):
        return False
    return not mochi.db.exists("select 1 from posts where id=? and visibility='followers'", object)

def visibility_sql(prefix, viewer, subscribed):
    """The where clause keeping a listing to what the viewer may see."""
    if viewer and subscribed:
        return ""
    return " and " + prefix + "visibility!='followers'"

def filters_sql(prefix, feed_column):
    """The where clause hiding posts whose text names a phrase the viewer
    filters on the feed (keyword filters)."""
    return " and not exists (select 1 from filters f where f.feed=" + feed_column + " and instr(lower(" + prefix + "body), lower(f.phrase))>0)"

# source_copy(source, original) -> {id, body, format, transformed} for the copy
# of a source feed's post made in the aggregating feed source["feed"], or None
# when none is made. One helper for every path that copies one (post_create,
# event_post_create, ingest_feed_posts), so none drifts: a followers-only post
# is for the source's followers, not the aggregating feed's readers or the
# networks it publishes to, and is left out; the source's transform may drop
# the post or rewrite its body; the copy carries the post's content warning,
# sensitive mark and language. original is the source feed's posts row.
def source_copy(source, original):
	if not original or (original.get("visibility") or "public") == "followers":
		return None
	body = original["body"]
	format = original.get("format") or "markdown"
	data = clean_post_data(original.get("data", ""))
	t_action, t_fields = transform_post(source.get("transform", ""), source["feed"], {"body": body})
	if t_action == "drop":
		return None
	transformed = t_fields.get("body") != body
	if transformed:
		body = t_fields["body"]
		format = "markdown"
		if data:
			d = json.decode(data, None) or {}
			d.pop("html", None)
			data = json.encode(d)
	body = printable(body)
	copy_id = mochi.uid()
	created = original["created"]
	mochi.db.execute("insert into posts (id, feed, body, data, format, created, updated, edited, up, down, mmdd, credibility, warning, sensitive, language) values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
		copy_id, source["feed"], body, data, format, created, original.get("updated") or created, original.get("edited", 0), original.get("up", 0), original.get("down", 0),
		compute_mmdd(created), original.get("credibility", 100), original.get("warning") or "", 1 if original.get("sensitive") else 0, original.get("language") or "")
	mochi.db.execute("insert into source_posts (source, post, guid) values (?, ?, ?) on conflict do nothing", source["id"], copy_id, original["id"])
	winner = mochi.db.row("select post from source_posts where source=? and guid=?", source["id"], original["id"])
	if not winner or winner["post"] != copy_id:
		# Another pass copied the post first: this copy is an orphan.
		mochi.db.execute("delete from posts where id=?", copy_id)
		return None
	return {"id": copy_id, "body": body, "format": format, "transformed": transformed}

# post_create keeps a post the feed's owner writes, in markdown or plain
# text, with the attachments save(post) keeps for it, sends it to the
# subscribers, copies it into the feeds that take this one as a source, and
# books its publishing to the feed's accounts or those named
# (schedule_post_publish), which runs once the create has answered. mentions
# is the ids the writer picked as mentioned (mention_ids), None from a client
# that sends none. Answers (post id, attachments, None), or (None, None,
# failure).
def post_create(feed, user_id, user_name, body, data, features, accounts, save, format="markdown", mentions=None, given=None):
	feed_id = feed["id"]
	post_uid = identifier(given)
	chosen = post_uid == given

	# A post sent again under the id its writer's client chose: once the
	# first has made the post, it is answered as the first was, and nothing is
	# done twice; while the first is still under way and has not, it is told
	# to wait. Any other holder of the id refuses it. The post's files are
	# saved before its row, so a create that failed saving them leaves no row
	# to be answered with, and a resend makes the post afresh, its claim
	# having gone with the call that failed. The made post is asked first, so
	# a create that died once its row was written is answered as made at
	# once, and again once this call holds the id: a first that made the post
	# since the test before let go of it on ending.
	held = post_held(post_uid, feed_id, user_id, chosen)
	if held:
		return held
	if not chosen:
		return post_make(feed, post_uid, user_id, user_name, body, data, features, accounts, save, format, mentions)
	if not creating_start(post_uid):
		return None, None, (409, "errors.still_sending")
	held = post_held(post_uid, feed_id, user_id, chosen)
	if held:
		return held
	return post_make(feed, post_uid, user_id, user_name, body, data, features, accounts, save, format, mentions)

# post_held(post_uid, feed_id, user_id, chosen) -> what a create under an id
# something here holds already answers: the post a resend asks for, as the
# first answered, or a refusal; None where nothing holds the id.
def post_held(post_uid, feed_id, user_id, chosen):
	if not identifier_held(post_uid):
		return None
	if chosen and post_repeat(post_uid, feed_id, user_id):
		return post_uid, attachment_list(post_uid), None
	return None, None, (409, "errors.duplicate_id")

# post_make writes the post post_create has cleared to be made, under
# post_uid. Answers as post_create does.
def post_make(feed, post_uid, user_id, user_name, body, data, features, accounts, save, format, mentions):
	feed_id = feed["id"]
	now = mochi.time.now()
	data_value = json.encode(data) if data else ""
	mmdd = compute_mmdd(now)

	# The files first: a failure saving them leaves no post to be answered
	# with.
	attachments = kept(post_uid) or save(post_uid)
	creating_race(post_uid, "files")

	# Unread for its writer too, like anyone's: a feed shown unread only lists
	# it until it has been on screen.
	mochi.db.execute("insert into posts (id, feed, body, data, format, created, updated, mmdd, author, mentions) values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
		post_uid, feed_id, body, data_value, format, now, now, mmdd, user_id, mention_stored(mentions))
	if features:
		clause, values = features_sql(features)
		mochi.db.execute("update posts set " + clause + " where id=?", *(values + [post_uid]))
	creating_race(post_uid, "row")
	# Copies on the accounts the feed publishes to, or those the writer chose
	# for this post, are made once the create has answered: each is a request
	# to another network, with the post's files, which can take minutes.
	# Subscribers learn of them as they are made (post/copies, decision 31).
	publishing_book(feed, post_uid, accounts, now)
	mochi.db.commit.fire("posts", "insert", post_uid)
	set_feed_updated(feed_id)

	post = mochi.db.row("select * from posts where id=?", post_uid)
	webmention_send(feed, post_uid, [body], post)

	# Send post to subscribers with attachment metadata piggybacked
	post_event = {"id": post_uid, "created": now, "body": body, "format": format}
	post_event.update(post_event_features(post))
	if data:
		post_event["data"] = data
	if mentions != None:
		post_event["mentions"] = mentions
	if attachments:
		post_event["attachments"] = [{"id": att["id"], "name": att["name"], "size": att["size"], "content_type": att.get("type", ""), "caption": att.get("caption", ""), "score": att.get("score", 0), "created": att.get("created", now)} for att in attachments]
	broadcast_event(feed_id, "post/create", post_event, user_id)
	if body:
		notify_mentions(feed_id, post_uid, body, user_id, user_name, "", mentions)

	# post/create WebSocket notification is fired by the commit hook on the
	# insert above (see mochi.db.commit.fire / on_db_commit).

	# Copy post into any local aggregating feeds that use this feed as a source
	# (source_copy leaves a followers-only post out).
	for source in mochi.db.rows("select id, feed, transform from sources where type='feed/posts' and url=?", feed_id) or []:
		copy = source_copy(source, post)
		if not copy:
			continue
		mochi.db.commit.fire("posts", "insert", copy["id"])
		set_feed_updated(source["feed"])
		publish_sourced(source["feed"], copy["id"], copy["body"], copy["format"], {"remote": post_uid, "feed": feed_id, "name": feed.get("name", ""), "link": post_link(feed_id, post_uid), "network": "mochi", "created": now, "transformed": copy["transformed"]})

	# Schedule AI tagging
	if feed.get("ai_mode", ""):
		mochi.schedule.after("schedule_ai_tag", {"feed": feed_id, "post": post_uid}, 0)

	follow(feed_id, post_uid)
	return post_uid, attachments, None

def action_post_create(a):
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return
    user_id = a.user.identity.id

    feed = get_feed(a)
    if not feed:
        a.error.label(404, "errors.feed_not_found")
        return
    feed_id = feed["id"]

    if not is_feed_owner(user_id, feed):
        a.error.label(403, "errors.access_denied")
        return

    # Parse extended data (checkin, travelling, etc.)
    data_str = a.input("data")
    data = None
    if data_str:
        data = json.decode(data_str, None)
        if data == None or not validate_post_data(data):
            a.error.label(400, "errors.invalid_data")
            return
        data = sanitize_post_data(data)

    # Check if post has content beyond text (checkin, travelling, or attachments)
    has_checkin = data and data.get("checkin")
    has_travelling = data and data.get("travelling")
    has_files = len(a.files("files")) > 0

    body = a.input("body")
    if not mochi.text.valid(body, "text"):
        # Allow empty body if there's a check-in, travelling, or attachments
        if not has_checkin and not has_travelling and not has_files:
            a.error.label(400, "errors.invalid_body")
            return
        body = ""

    # Optional per-file captions: a JSON array of strings aligned with the
    # files' order, stored on the attachment rows and fanned out with them.
    captions = []
    captions_raw = a.input("captions")
    if captions_raw:
        decoded = json.decode(captions_raw, None)
        if type(decoded) != "list" or len(decoded) > 100:
            a.error.label(400, "errors.invalid_data")
            return
        for raw in decoded:
            caption = str(raw)
            if len(caption) > 1000:
                a.error.label(400, "errors.invalid_data")
                return
            captions.append(caption)

    # The accounts this post goes to, where the writer overrides the feed's list.
    accounts, accounts_ok = publish_inputs(a)
    if not accounts_ok:
        a.error.label(400, "errors.invalid_accounts")
        return

    # Visibility, content warning, sensitive flag, language and poll (phase 17).
    features, poll, features_ok = post_features_input(a)
    if not features_ok:
        a.error.label(400, "errors.invalid_data")
        return
    if poll:
        data = dict(data) if data else {}
        data["poll"] = poll

    # A link to a post on another network is quoted: its text, image and
    # author travel with the post, so subscribers see the quote as the writer
    # did.
    quote = post_quote(body) if body else None
    if quote:
        data = dict(data) if data else {}
        data["quote"] = quote

    # A file that cannot be saved is refused before anything is begun.
    if not attachment_fits(a):
        a.error.label(413, "errors.upload_too_large")
        return

    # What a copy on another network went without is told once its step has
    # run, by a notification and on the post (schedule_post_publish).
    post_uid, attachments, failure = post_create(feed, user_id, a.user.identity.name, body, data, features, accounts, lambda post: attachment_save(a, post, captions=captions), mentions=mention_ids(a.input("mentions")), given=a.input("id"))
    if failure:
        fail(a, failure)
        return
    return {
        "data": {
            "id": post_uid,
            "feed": feed_visible(feed, is_feed_owner(user_id, feed)),
            "attachments": attachments
        }
    }

# Mark specific posts as read
def action_posts_read(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id
	posts = a.inputs("post")
	if not posts:
		return {"data": {"ok": True}}
	now = mochi.time.now()
	feed_data = get_feed(a)
	if feed_data and not is_feed_owner(user_id, feed_data) and not is_user_subscribed(user_id, feed_data["id"]):
		a.error.label(403, "errors.access_denied")
		return
	feed_id = feed_data["id"] if feed_data else ""
	for post_id in posts:
		if mochi.text.valid(post_id, "id"):
			if feed_id:
				# Scope to the authorized feed so a post id belonging to another
				# feed can't be marked read through this feed's endpoint. A post
				# not held here (deleted while a page still listed it) is marked
				# nothing: no row is made for it.
				mochi.db.execute("update posts set read=? where id=? and feed=? and read=0", now, post_id, feed_id)
			else:
				# Aggregate "All feeds" mark-read has no feed context. Post ids are
				# globally unique (primary key), so id alone targets the right row.
				mochi.db.execute("update posts set read=? where id=? and read=0", now, post_id)
	return {"data": {"ok": True}}

# Mark all posts in a feed (or all feeds) as read
def action_read_all(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id
	feed_data = get_feed(a)
	if feed_data and not is_feed_owner(user_id, feed_data) and not is_user_subscribed(user_id, feed_data["id"]):
		a.error.label(403, "errors.access_denied")
		return
	now = mochi.time.now()
	if feed_data:
		mochi.db.execute("update feeds set read=? where id=?", now, feed_data["id"])
		mochi.db.execute("update posts set read=? where feed=? and read=0", now, feed_data["id"])
	else:
		# The route is entity-scoped, so an unresolvable feed means it is gone.
		# Falling through here marked every feed and every post read.
		a.error.label(404, "errors.feed_not_found")
		return
	return {"data": {"ok": True, "read": now}}

# Mark every feed the caller owns or subscribes to as read, in one request. The
# aggregate "All feeds" view used to fire one entity-scoped read-all per feed
# (#176); this class-level action does the whole set at once.
def action_read_all_class(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	now = mochi.time.now()

	feed_ids = listed_feeds(a.user.identity.id)
	for fid in feed_ids:
		mochi.db.execute("update feeds set read=? where id=?", now, fid)
		mochi.db.execute("update posts set read=? where feed=? and read=0", now, fid)

	return {"data": {"ok": True, "read": now, "feeds": len(feed_ids)}}

# listed_feeds(user_id) -> list: the feeds All feeds spans, those the user owns
# and those they subscribe to.
def listed_feeds(user_id):
	feed_ids = {}
	for fid in owned_set():
		feed_ids[fid] = True
	for row in mochi.db.rows("select feed from subscribers where id=?", user_id) or []:
		feed_ids[row["feed"]] = True
	return list(feed_ids.keys())

# Edit a post (owner only)
# post_edit changes a post: on a feed the user owns, as post_revise does; in
# a feed of someone else's, asked of its owner, whose post/edit/submit checks
# and applies it the same way and answers. On the owner's own server
# change(post, feed) changes the attachments; asked of the owner, attachments
# describes the change instead: None for none, else the order to keep the
# post's attachments in (None to leave it), their captions by id, and how
# many files are added. format is the body's where the edit sets it, "text"
# for text written in an app of another network; None keeps the post's own.
# Answers (result, None) or (None, failure).
def post_edit(feed_id, post_id, user_id, body, data, features, change, unsent=None, attachments=None, format=None, mentions=None, name=None):
	info = feed_by_id(user_id, feed_id)
	if not info:
		return None, (404, "errors.feed_not_found")

	if owned(info["id"]):
		return post_revise(info, post_id, user_id, body, data, features, change, unsent, user_id, format, mentions, name)

	elif info.get("server"):
		# Remote feed - ask its owner, who checks the editor may edit the post
		# and answers with the edit's result or its refusal.
		peer = mochi.remote.peer(info["server"])
		if not peer:
			return None, (502, "errors.unable_to_connect")
		payload = {"post": post_id, "body": body}
		if data:
			payload["data"] = data
		if features:
			payload.update(features)
		if format:
			payload["format"] = format
		if mentions != None:
			payload["mentions"] = mentions
		if attachments:
			# A file added would have to reach the owner's server, which this
			# request does not carry, so the edit is refused rather than
			# answered as though it were added. The owner removes, orders and
			# captions the attachments the post already has. A placeholder
			# whose file was never sent is dropped, as the owner's own form
			# drops it, and an order of nothing but such placeholders leaves
			# the attachments as they are.
			if attachments.get("added"):
				return None, (400, "errors.attachments_remote")
			order = attachments.get("order")
			if order != None:
				kept = [item for item in order if not item.startswith("new:")]
				if kept or not order:
					payload["order"] = kept
			captions = {key: value for key, value in (attachments.get("captions") or {}).items() if not key.startswith("new:")}
			if captions:
				payload["captions"] = captions
		response = mochi.remote.request(info["id"], "feeds", "post/edit/submit", payload, peer)
		if response.get("error"):
			return None, remote_failure(response, 403)
		lines = response.get("unsent")
		if unsent != None and listlike(lines):
			unsent.extend([str(line) for line in lines])
		return {"success": True}, None

	return None, (403, "errors.not_allowed")

# post_revise edits a post of a feed this server holds, info, for editor: a
# post they wrote or one in a feed they manage. Its text, data and features
# change, with change(post, feed) changing its attachments, and it is
# published again and sent to the subscribers, but for exclude. Of the post's
# data an edit changes the check-in and the travelling pair alone, each taken
# from data or, absent there, removed; the rest (its article, quote, poll with
# its votes, media) stays as stored, so a client need not send it back.
# The body is in format where given ("markdown" or "text"), else in the
# post's own, and goes out to the networks as that.
# The subscribers the edit newly mentions are told, as a new post's are:
# mentions is the ids its client picked (mention_ids), None from one that
# sends none; name is the editor's, else taken from the feed's roster.
# Answers (result, None) or (None, failure).
def post_revise(info, post_id, editor, body, data, features, change, unsent, exclude, format=None, mentions=None, name=None):
	post = mochi.db.row("select * from posts where id=? and feed=?", post_id, info["id"])
	if not post:
		return None, (404, "errors.post_not_found")

	if post.get("author") != editor and not check_access_user(editor, info["id"], "manage"):
		return None, (403, "errors.not_allowed_edit_post")

	if format not in ("markdown", "text"):
		format = post.get("format") or "markdown"

	stored = json.decode(post.get("data", "") or "{}", None)
	merged = dict(stored) if type(stored) == "dict" else {}
	for key in ["checkin", "travelling"]:
		value = data.get(key) if data else None
		if value:
			merged[key] = value
		else:
			merged.pop(key, None)

	now = mochi.time.now()
	data_value = json.encode(merged) if merged else ""
	before = mochi.db.row("select body, mentions from posts where id=?", post_id)
	mochi.db.execute("update posts set body=?, data=?, format=?, updated=?, edited=? where id=?", body, data_value, format, now, now, post_id)
	# The people picked in the edited text replace the stored ids; an edit
	# from a client that sends none leaves them.
	if mentions != None:
		mochi.db.execute("update posts set mentions=? where id=?", mention_stored(mentions), post_id)
	if features:
		clause, values = features_sql(features)
		mochi.db.execute("update posts set " + clause + " where id=?", *(values + [post_id]))
	mochi.db.commit.fire("posts", "update", post_id)

	failure = change(post_id, info)
	if failure:
		return None, failure

	post = mochi.db.row("select * from posts where id=?", post_id)
	edit_event = {"post": post_id, "body": body, "format": format, "edited": now}
	edit_event.update(post_event_features(post))
	if merged:
		edit_event["data"] = merged
	if mentions != None:
		edit_event["mentions"] = mentions
	edit_event["attachments"] = attachment_list(post_id, info["id"])
	edit_event["copies"] = publish_update(info, post_id, body, format, edit_event["attachments"], post, unsent)
	webmention_send(info, post_id, [before["body"] if before else "", body], post)
	broadcast_event(info["id"], "post/edit", edit_event, exclude)
	if body:
		if name == None:
			row = mochi.db.row("select name from subscribers where feed=? and id=?", info["id"], editor)
			name = row["name"] if row else (mochi.entity.name(editor) if mochi.text.valid(editor, "entity") else "")
		notify_mentions(info["id"], post_id, body, editor, name, "", mentions, mention_past(before))

	# post/edit WebSocket notification is fired by the commit hook on
	# the update above (see mochi.db.commit.fire / on_db_commit).

	# Re-tag with AI if enabled
	if info.get("ai_mode", ""):
		mochi.db.execute("delete from tags where object=? and source='ai'", post_id)
		ai_entities_cancel(post_id)
		mochi.schedule.after("schedule_ai_tag", {"feed": info["id"], "post": post_id}, 0)

	return {"success": True}, None

def action_post_edit(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed_id = a.input("feed")
	post_id = a.input("post")
	body = a.input("body")

	if not mochi.text.valid(body, "text"):
		a.error.label(400, "errors.invalid_body")
		return

	# Parse extended data (checkin, travelling, etc.)
	data_str = a.input("data")
	data = None
	if data_str:
		data = json.decode(data_str, None)
		if data == None or not validate_post_data(data):
			a.error.label(400, "errors.invalid_data")
			return
		# Validated but not sanitized: an rss.link the validator accepts can
		# still be a javascript: URL, and this is the copy that goes out to
		# every subscriber.
		data = sanitize_post_data(data)

	# Visibility, content warning, sensitive flag and language may change.
	features, _, features_ok = post_features_input(a)
	if not features_ok:
		a.error.label(400, "errors.invalid_data")
		return

	# Order list includes existing IDs and "new:N" placeholders for new files.
	# The web client sends it as one JSON array, so an empty array - every
	# attachment removed - still arrives. Older clients send one field per
	# item, where an empty list cannot be told apart from no change, so none
	# at all is None.
	order = a.inputs("order")
	if len(order) == 1 and order[0].startswith("["):
		decoded = json.decode(order[0], None)
		if type(decoded) != "list":
			a.error.label(400, "errors.invalid_data")
			return
		order = [str(item) for item in decoded]
	elif not order:
		order = None

	# Optional caption edits: a JSON object keyed by attachment id or
	# "new:N" placeholder. Applied only to rows this post holds.
	captions = {}
	captions_raw = a.input("captions")
	if captions_raw:
		decoded = json.decode(captions_raw, None)
		if type(decoded) != "dict" or len(decoded) > 100:
			a.error.label(400, "errors.invalid_data")
			return
		for key in decoded:
			caption = str(decoded[key])
			if len(caption) > 1000:
				a.error.label(400, "errors.invalid_data")
				return
			captions[key] = caption

	def change(post_id, info):
		"""The attachment changes the form asks for, the answer to a
		failing one."""
		# Save new attachments first (if any files were uploaded), with their
		# captions aligned to the placeholders' upload order.
		new_total = 0
		for item in order or []:
			if item.startswith("new:"):
				new_total += 1
		new_captions = [captions.get("new:" + str(i), "") for i in range(new_total)]
		new_attachments = attachment_save(a, post_id, captions=new_captions)

		# Build final order by replacing "new:N" placeholders with actual IDs
		final_order = []
		for item in order or []:
			if item.startswith("new:"):
				if not decimal(item[4:]):
					continue
				idx = int(item[4:])
				if idx < len(new_attachments):
					final_order.append(new_attachments[idx]["id"])
			else:
				final_order.append(item)

		if final_order or order == []:
			attachments_keep(post_id, info["id"], final_order, new_attachments)

		post_captions(post_id, info["id"], captions)
		return None

	# What a copy on another network went without, for the client to say.
	unsent = []
	attachments = {"order": order, "captions": captions, "added": len(a.files("files"))}
	result, failure = post_edit(feed_id, post_id, user_id, body, data, features, change, unsent, attachments, mentions=mention_ids(a.input("mentions")), name=a.user.identity.name)
	if failure:
		fail(a, failure)
		return
	result = dict(result)
	result["unsent"] = unsent
	return {"data": result}

# post_captions sets the captions given by attachment id on the post's own
# attachments, so an id from another post cannot be annotated through it.
def post_captions(post_id, feed_id, captions):
	if not captions:
		return
	for att in attachment_list(post_id, feed_id):
		if att["id"] in captions and captions[att["id"]] != att.get("caption", ""):
			attachment_update(att["id"], captions[att["id"]], att.get("description", ""))  # attachment-ok: the post's own attachments, for an edit its callers allowed

# attachments_keep keeps a post's attachments in the order given, its own
# and those just added, and lets the rest go.
def attachments_keep(post_id, feed_id, final_order, new_attachments):
	# Delete attachments not in the final order
	existing = attachment_list(post_id, feed_id)
	for att in existing:
		if att["id"] not in final_order:
			attachment_delete(att["id"])  # attachment-ok: the post's own attachments, for an edit its callers allowed
			# Comments anchored to a removed image keep their text and
			# become plain comments; a remark is not deleted with the
			# photo it was about.
			mochi.db.execute("update comments set attachment='' where post=? and attachment=?", post_id, att["id"])

	# Reorder attachments belonging to this post (positions start at 1). A
	# caller-supplied id naming another post's attachment is skipped, so
	# it cannot be re-ranked through this route (#318).
	held = [att["id"] for att in existing] + [att["id"] for att in new_attachments]
	position = 0
	for att_id in final_order:
		if att_id not in held:
			continue
		position += 1
		attachment_move(att_id, position)  # attachment-ok: only ids the post holds, for an edit its callers allowed

# Delete a post (owner only)
# post_delete deletes a post: on a feed the user owns, as post_remove does;
# in a feed of someone else's, asked of its owner, whose post/delete/submit
# checks and deletes it the same way and answers. Answers (result, None) or
# (None, failure).
def post_delete(feed_id, post_id, user_id):
	info = feed_by_id(user_id, feed_id)
	if not info:
		return None, (404, "errors.feed_not_found")

	if owned(info["id"]):
		return post_remove(info, post_id, user_id, user_id)

	elif info.get("server"):
		# Remote feed - ask its owner, who checks the user may delete the post
		# and answers with the result or its refusal.
		peer = mochi.remote.peer(info["server"])
		if not peer:
			return None, (502, "errors.unable_to_connect")
		response = mochi.remote.request(info["id"], "feeds", "post/delete/submit", {"post": post_id}, peer)
		if response.get("error"):
			return None, remote_failure(response, 403)
		return {"success": True}, None

	return None, (403, "errors.not_allowed")

# post_remove deletes a post of a feed this server holds, info, for remover:
# a post they wrote, or one in a feed they manage. Its comments, reactions,
# attachments and copies go with it, and the delete is sent to the
# subscribers, but for exclude. Answers (result, None) or (None, failure).
def post_remove(info, post_id, remover, exclude):
	post = mochi.db.row("select * from posts where id=? and feed=?", post_id, info["id"])
	if not post:
		return None, (404, "errors.post_not_found")

	if post.get("author") != remover and not check_access_user(remover, info["id"], "manage"):
		return None, (403, "errors.not_allowed_delete_post")

	publish_delete(post_id)
	mochi.db.execute("delete from tags where object=?", post_id)
	mochi.db.execute("delete from reactions where post=?", post_id)
	mochi.db.execute("delete from boosts where post=?", post_id)
	# The comments' replies on the network go with the post (decision 25),
	# and so do their attachments.
	for c in mochi.db.rows("select id from comments where post=?", post_id):
		reply_delete(c["id"])
		attachment_clear(c["id"], kind="comment")  # attachment-ok: comments of a post the remover may delete, checked above
	mochi.db.execute("delete from comments where post=?", post_id)
	mochi.db.execute("delete from post_scores where post=?", post_id)
	attachment_clear(post_id)  # attachment-ok: a post the remover may delete, checked above
	mochi.db.execute("delete from posts where id=?", post_id)
	mochi.db.execute("delete from follows where post=?", post_id)

	broadcast_event(info["id"], "post/delete", {"post": post_id}, exclude)

	# Send WebSocket notification for real-time UI updates (to owner and all subscribers)
	broadcast_websocket(info["id"], {"type": "post/delete", "feed": info["id"], "post": post_id, "sender": remover})

	return {"success": True}, None

def action_post_delete(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed_id = a.input("feed")
	post_id = a.input("post")

	result, failure = post_delete(feed_id, post_id, user_id)
	if failure:
		fail(a, failure)
		return
	return {"data": result}

def action_subscribe(a): # feeds_subscribe
	if not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed_id = a.input("feed")
	server = a.input("server")
	# peer: a libp2p peer id from a mochi://<peer>/<feed> share link. Reaches a
	# PRIVATE feed with no directory listing - the owner shared its location
	# directly (#209). Takes precedence over server-hostname resolution.
	peer = a.input("peer")
	if not mochi.text.valid(feed_id, "entity"):
		a.error.label(400, "errors.invalid_id")
		return

	# You can't subscribe to your own feed (matches action_unsubscribe). Beyond
	# being meaningless, it would overwrite the owned feeds row with a non-empty
	# server and reset privacy, bypassing serve_attachment's private-feed gate.
	if owned(feed_id):
		a.error.label(400, "errors.you_own_feed")
		return

	# Get feed info from remote or directory
	schema = None
	if peer or server:
		if not peer:
			peer = mochi.remote.peer(server)
		if not peer:
			a.error.label(502, "errors.unable_to_connect")
			return
		response = mochi.remote.request(feed_id, "feeds", "info", {"feed": feed_id}, peer)
		if response.get("error"):
			remote_error(a, response, 404)
			return
		feed_name = remote_name(response.get("name"), feed_id)
	else:
		# Use directory lookup when no server specified
		directory = mochi.directory.get(feed_id)
		if directory == None or len(directory) == 0:
			a.error.label(404, "errors.feed_not_in_directory")
			return
		# The name the feed's owner published, held to the same rule.
		feed_name = remote_name(directory.get("name"), feed_id)
		server = "" if development("fail/location", False) else directory.get("location", "")
		if server:
			peer = mochi.remote.peer(server)

	fp = mochi.entity.fingerprint(feed_id) or ""
	# populated=0 until a schema arrives and is stored (feed_completed), here or
	# by the pull the owner's answer to the subscribe starts when this one did
	# not (event_sync_complete).
	# Upsert only the sync columns; a re-subscribe must preserve the user's own
	# banner, sort, read, ai_* and synced columns (replace-into wiped them).
	mochi.db.execute("insert into feeds ( id, name, subscribers, updated, server, fingerprint, populated ) values ( ?, ?, 1, ?, ?, ?, 0 ) on conflict(id) do update set name=excluded.name, updated=excluded.updated, server=excluded.server, fingerprint=excluded.fingerprint, populated=0",
		feed_id, feed_name, mochi.time.now(), server or ("p2p/" + peer if peer else ""), fp)
	mochi.db.execute("replace into subscribers ( feed, id, name ) values ( ?, ?, ? )", feed_id, user_id, a.user.identity.name)

	# Update subscriber count accurately using count query
	mochi.db.execute("update feeds set subscribers=(select count(*) from subscribers where feed=?), updated=? where id=?", feed_id, mochi.time.now(), feed_id)

	# The schema, asked for as a subscriber: the owner registers this user
	# before reading its first part, so nothing changes between the two
	# unseen. The feed is held already, so a post the owner broadcasts
	# meanwhile lands. The stamp holds off a resync an event starts before the
	# pull is stored: its completion would end the withholding of what the
	# owner removes meanwhile, and this older pull would then bring it back.
	# Only the first part is taken here, so the subscribe answers its client
	# in time; a continuation takes the rest and completes the subscription.
	mochi.db.execute("update feeds set synced=? where id=?", mochi.time.now(), feed_id)
	if peer:
		if development("fail/subscribe", False):
			schema = {"error": "errors.remote"}
		else:
			schema = schema_fetch(feed_id, peer, SCHEMA_START, None if development("fail/name", False) else a.user.identity.name)
	if development("races/resync", False):
		request_resync(feed_id)
	if schema_arrived(schema):
		if development("parts/first", False):
			schema_import(feed_id, schema)
		elif insert_feed_schema(feed_id, schema, peer, None, 0, 0, True):
			feed_completed(feed_id)
	else:
		mochi.db.execute("update feeds set synced=0 where id=?", feed_id)

	mochi.log.debug("subscribe: sending P2P message from=%s to=%s", user_id, feed_id)
	# Register with the owner. For a private feed reached by a bootstrap peer,
	# send directly to that peer - the feed isn't resolvable via the directory,
	# and this inbound registration is what teaches the owner our location so
	# fan-out flows back (#209).
	registration = {"name": a.user.identity.name}
	if development("fail/message", False):
		send_result = None
	elif peer:
		send_result = mochi.message.send.peer(peer, headers(user_id, feed_id, "subscribe"), registration)
	else:
		send_result = mochi.message.send(headers(user_id, feed_id, "subscribe"), registration)
	if send_result:
		mochi.log.info("subscribe: P2P send failed: %s", send_result)
	mochi.broadcast.touch(feed_id)

	return {
		"data": {"fingerprint": mochi.entity.fingerprint(feed_id)}
	}

def action_unsubscribe(a): # feeds_unsubscribe
	if not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed_id = a.input("feed")
	if not mochi.text.valid(feed_id, "entity") and not mochi.text.valid(feed_id, "fingerprint"):
		a.error.label(400, "errors.invalid_id")
		return

	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		a.error.label(404, "errors.feed_not_found")
		return
	
	# feed_id might be fingerprint, ensure it is full entity id
	feed_id = feed_data["id"]

	if is_feed_owner(user_id, feed_data):
		a.error.label(400, "errors.you_own_feed")
		return

	# The subscription goes first: a pull it began stops at its next part
	# (schema_held).
	mochi.db.execute("delete from subscribers where feed=? and id=?", feed_id, user_id)
	registration_send(feed_data["server"], headers(user_id, feed_id, "unsubscribe"), {})

	# Only delete feed data if no sources still reference this feed. A feed
	# kept for a source still loses the subscription's pending pulls, which
	# would otherwise run for a subscription made again before they come due.
	if not mochi.db.exists("select 1 from sources where type='feed/posts' and url=?", feed_id):
		feed_drop(feed_id)
	else:
		pull_cancel(feed_id, True)

	return {"data": {"success": True}}

# feed_drop(feed_id) deletes a feed held here from another server, and every
# row of it. Its pending pulls are cancelled, and a pull under way stops at its
# next part once the feeds row is gone (schema_held). The rows go in one
# transaction: a part a pull imports beside the drop then lands wholly before
# it, and goes with the rest, or wholly after, where a post, comment or
# reaction needs a feed or post that is gone and is not written (schema_import).
# Interleaved, a post landing between the posts' delete and the feed's made
# the feed's fail on its foreign key. tags, post_scores, source_posts and saved
# key on the post, not the feed, so they go by the feed's posts, as do the
# attachments a part stored after the clearing before the transaction.
def feed_drop(feed_id):
	pull_cancel(feed_id)
	# The library sweep only removes files with no row, so the rows must go
	# here or every image the feed carried stays on disk forever.
	for row in mochi.db.rows("select id from posts where feed=?", feed_id) or []:
		attachment_clear(row["id"])  # attachment-ok: callers drop a feed the user unsubscribed from, or one its owner deleted (sender is the feed)
	for row in mochi.db.rows("select id from comments where feed=?", feed_id) or []:
		attachment_clear(row["id"], kind="comment")  # attachment-ok: as above
	rss_tokens_revoke(feed_id)
	raced = development("races/import", False)
	if raced:
		schema_import(feed_id, schema_fetch(feed_id, mochi.remote.peer(mochi.db.row("select server from feeds where id=?", feed_id)["server"]), SCHEMA_START))
	handle = mochi.db.transaction()
	feed_rows_delete(handle, feed_id)
	handle.commit()
	if raced:
		schema_import(feed_id, schema_fetch(feed_id, None, SCHEMA_START))

# feed_rows_delete(handle, feed_id) deletes, in the transaction handle, every
# row of a feed: those keyed on the feed, on its posts and on its comments. One
# list for both ways a feed goes (feed_drop, action_delete), so neither falls
# behind the tables the other clears. Files, network copies and the access
# rules are the callers'.
def feed_rows_delete(handle, feed_id):
	handle.execute("delete from tags where object in (select id from posts where feed=?)", feed_id)
	handle.execute("delete from post_scores where post in (select id from posts where feed=?)", feed_id)
	handle.execute("delete from source_posts where post in (select id from posts where feed=?)", feed_id)
	handle.execute("delete from source_posts where source in (select id from sources where feed=?)", feed_id)
	handle.execute("delete from saved where feed in (?, '') and post in (select id from posts where feed=?)", feed_id, feed_id)
	handle.execute("delete from attachments where entity!='' and ((kind='object' and object in (select id from posts where feed=?)) or (kind='comment' and object in (select id from comments where feed=?)))", feed_id, feed_id)
	handle.execute("delete from reactions where feed=?", feed_id)
	handle.execute("delete from boosts where post in (select id from posts where feed=?)", feed_id)
	handle.execute("delete from copies where post in (select id from posts where feed=?)", feed_id)
	handle.execute("delete from publishing where feed=?", feed_id)
	handle.execute("delete from images where feed=?", feed_id)
	handle.execute("delete from votes where post in (select id from posts where feed=?)", feed_id)
	handle.execute("delete from likes where object in (select id from posts where feed=?) or object in (select id from comments where feed=?)", feed_id, feed_id)
	handle.execute("delete from replies where comment in (select id from comments where feed=?)", feed_id)
	handle.execute("delete from confirmations where comment in (select id from comments where feed=?)", feed_id)
	handle.execute("delete from comments where feed=?", feed_id)
	handle.execute("delete from posts where feed=?", feed_id)
	handle.execute("delete from sources where feed=?", feed_id)
	handle.execute("delete from follows where feed=?", feed_id)
	handle.execute("delete from notifications where feed=?", feed_id)
	handle.execute("delete from subscribers where feed=?", feed_id)
	handle.execute("delete from withheld where feed=?", feed_id)
	handle.execute("delete from categories where feed=?", feed_id)
	handle.execute("delete from submissions where feed=?", feed_id)
	handle.execute("delete from score_cache where feed=?", feed_id)
	handle.execute("delete from filters where feed=?", feed_id)
	handle.execute("delete from imports where feed=?", feed_id)
	handle.execute("delete from waiting where feed=?", feed_id)
	handle.execute("delete from placements where feed=?", feed_id)
	handle.execute("delete from poll_locks where feed=?", feed_id)
	handle.execute("delete from feeds where id=?", feed_id)

# pull_cancel(feed_id, subscription) cancels the pending pulls of a feed held
# from another server: every one, or with subscription only the subscription's
# own - the continuations of a pull it began, and the fills that would register
# it with the owner again.
def pull_cancel(feed_id, subscription=False):
	for scheduled in mochi.schedule.list():
		if scheduled.data.get("feed") != feed_id:
			continue
		if scheduled.event == "schedule_schema" and (not subscription or scheduled.data.get("subscribed") == True):
			scheduled.cancel()
		elif scheduled.event == "schedule_fill" and (not subscription or scheduled.data.get("name")):
			scheduled.cancel()

# Revoke a feed's RSS access tokens (the core tokens, not just the rss rows) so a
# removed feed's ?token= URL stops authenticating. No-op when the feed has no RSS
# tokens, so it is safe to call from every feed-removal path.
def rss_tokens_revoke(entity_id):
	for r in mochi.db.rows("select token from rss where entity=?", entity_id) or []:
		mochi.token.delete(r["token"])
	mochi.db.execute("delete from rss where entity=?", entity_id)

# Delete a feed (owner only)
def action_delete(a):
	if not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed_id = a.input("feed")
	if not mochi.text.valid(feed_id, "entity"):
		a.error.label(400, "errors.invalid_feed_id")
		return

	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		a.error.label(404, "errors.feed_not_found")
		return

	if not is_feed_owner(user_id, feed_data):
		a.error.label(403, "errors.not_feed_owner")
		return

	feed_delete(feed_id, user_id)
	return {"data": {"success": True}}

# Delete a feed the user owns, which the caller has checked, and everything of
# it: its subscribers told, its copies on other networks, files, sources, rows,
# access rules and entity.
def feed_delete(feed_id, user_id):
	# Notify subscribers that feed is being deleted (before removing subscriber list)
	broadcast_event(feed_id, "deleted", {"feed": feed_id})

	# Its copies on other networks go with it, and the replies its comments
	# went out as (reply_delete, as a deleted comment withdraws them).
	publish_feed_delete(feed_id)
	for comment in mochi.db.rows("select id from comments where feed=?", feed_id) or []:
		reply_delete(comment["id"])

	# The files of every post and comment: the library sweep only removes
	# files with no row, so the rows must go here.
	for post in mochi.db.rows("select id from posts where feed=?", feed_id) or []:
		attachment_clear(post["id"])  # attachment-ok: callers delete a feed they checked the user owns (action_delete, function_delete)
	for comment in mochi.db.rows("select id from comments where feed=?", feed_id) or []:
		attachment_clear(comment["id"], kind="comment")  # attachment-ok: as above

	# Each source goes as a removed one does, so what it follows or reads
	# outside is ended rather than left delivering to a feed that is gone.
	for source in mochi.db.rows("select * from sources where feed=?", feed_id) or []:
		mochi.db.execute("delete from source_posts where source=?", source["id"])
		mochi.db.execute("delete from sources where id=?", source["id"])
		source_leave(feed_id, source, user_id)

	# Every row of the feed, as feed_drop deletes a feed held from elsewhere.
	rss_tokens_revoke(feed_id)
	handle = mochi.db.transaction()
	feed_rows_delete(handle, feed_id)
	handle.commit()

	# Its access rules, and its entity in the directory.
	mochi.access.clear.resource("feed/" + feed_id)
	mochi.entity.delete(feed_id)

# Rename a feed
def action_rename(a):
	if not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed_id = a.input("feed")
	if not mochi.text.valid(feed_id, "entity"):
		a.error.label(400, "errors.invalid_feed_id")
		return

	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		a.error.label(404, "errors.feed_not_found")
		return

	if not is_feed_owner(user_id, feed_data):
		a.error.label(403, "errors.not_feed_owner")
		return

	name = a.input("name")
	if not name or not mochi.text.valid(name, "name"):
		a.error.label(400, "errors.invalid_name")
		return

	# Update entity (triggers directory update and timestamp reset for public feeds)
	mochi.entity.update(feed_id, name=name)

	# Update local feeds table
	mochi.db.execute("update feeds set name=? where id=?", name, feed_id)

	# Broadcast to subscribers
	if owned(feed_data["id"]):
		broadcast_event(feed_id, "update", {"name": name})

	return {"data": {"success": True}}

def action_privacy(a):
	"""Make an owner's feed public or private after it is made: its listing in
	the directory, the access feed_create gives a public feed (anyone views,
	anyone signed in comments), and the subscribers' copies. Only a public
	feed publishes to other networks, so a feed made private is changed here
	rather than made again."""
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	if not is_feed_owner(user_id, feed):
		a.error.label(403, "errors.not_feed_owner")
		return
	privacy = a.input("privacy", "")
	if privacy not in ["public", "private"]:
		a.error.label(400, "errors.invalid_privacy")
		return
	feed_id = feed["id"]
	mochi.entity.update(feed_id, privacy=privacy)
	mochi.db.execute("update feeds set privacy=? where id=?", privacy, feed_id)
	resource = "feed/" + feed_id
	# Levels are ceilings, several rows each, so a private feed takes every
	# row of the two wildcards: one left behind, + view say, would still
	# admit anyone signed in.
	if privacy == "public":
		access_ceiling("*", resource, "view", user_id)
		access_ceiling("+", resource, "comment", user_id)
	else:
		for subject in ["*", "+"]:
			for op in ACCESS_LEVELS + ["*"]:
				mochi.access.revoke(subject, resource, op)
	if owned(feed_id):
		broadcast_event(feed_id, "update", {"privacy": privacy})
	return {"data": {"privacy": privacy}}

# Get banner text (owner only, for settings editor)
def action_banner_get(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	if not is_feed_owner(user_id, feed):
		a.error.label(403, "errors.not_feed_owner")
		return
	return {"data": {"banner": feed.get("banner", "")}}

# Set banner text (owner only)
def action_banner_set(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	if not is_feed_owner(user_id, feed):
		a.error.label(403, "errors.not_feed_owner")
		return
	banner = a.input("banner", "")
	if len(banner) > 10000:
		a.error.label(400, "errors.banner_too_long")
		return
	mochi.db.execute("update feeds set banner=? where id=?", banner, feed["id"])
	if owned(feed["id"]):
		broadcast_event(feed["id"], "update", {"banner": banner})
	return {"data": {"success": True}}

# The most people a post or comment names as mentioned.
MENTIONS_MAXIMUM = 50

# mention_ids(value) -> the people a post or comment names as mentioned: the
# client's `mentions`, a JSON array in a form field or a list in an event,
# kept to entity ids, each once, at most MENTIONS_MAXIMUM. None when none was
# sent, as from a client or server that predates it, whose text is then
# matched by name (mention_named) for one release.
def mention_ids(value):
	if value == None or value == "":
		return None
	if type(value) == "string":
		value = json.decode(value, None)
	if not listlike(value):
		return None
	ids = []
	for id in value:
		if len(ids) >= MENTIONS_MAXIMUM:
			break
		if type(id) == "string" and mochi.text.valid(id, "entity") and id not in ids:
			ids.append(id)
	return ids

# mention_stored(ids) -> a row's mentions column for mention_ids' answer: the
# JSON list, or '' where the writer's client sent none.
def mention_stored(ids):
	return json.encode(ids) if ids != None else ""

# mention_reaches(subscriber, name, body, mentions) -> whether a post or
# comment mentions the subscriber: by their name in its text, and where its
# writer's ids came (a list, or a row's stored column) by id as well. The ids
# choose between people of one name and never stand for the text, so a
# writer cannot tell people its text does not visibly mention.
def mention_reaches(subscriber, name, body, mentions):
	if not mention_named(body, name):
		return False
	ids = mention_ids(mentions) if type(mentions) == "string" else mentions
	return ids == None or subscriber in ids

# mention_before(subscriber, name, before, mentions) -> whether the text an
# edit replaced already mentioned the subscriber, so the edit does not tell
# them again. before is {"body", "mentions"}: the old text and the row's
# stored column. The stored ids decide where its writer's client sent some,
# else the old text's names; an edit whose client sends no ids (mentions
# None) is matched by name, so a name the old text held counts as mentioned
# before as well.
def mention_before(subscriber, name, before, mentions):
	stored = mention_ids(before.get("mentions", "") or "")
	if stored != None:
		if subscriber in stored:
			return True
	elif mention_named(before.get("body", ""), name):
		return True
	return mentions == None and mention_named(before.get("body", ""), name)

# mention_past(row) -> mention_before's before for a post or comment row read
# ahead of its edit.
def mention_past(row):
	if not row:
		return {"body": "", "mentions": ""}
	return {"body": row.get("body") or "", "mentions": row.get("mentions") or ""}

# mention_token(name) -> the @[Name] token a composer writes for a person, a
# backslash and a ] in the name each escaped with a backslash, as lib/web's
# mentionToken writes it.
def mention_token(name):
	return "@[" + name.replace("\\", "\\\\").replace("]", "\\]") + "]"

# mention_named(body, name) -> whether body mentions a person by name: the
# escaped token, or the raw one a client from before escaping wrote. The
# fallback for a post or comment that names no ids.
def mention_named(body, name):
	if not name:
		return False
	text = (body or "").lower()
	return mention_token(name).lower() in text or ("@[" + name + "]").lower() in text

def notify_mentions(feed_id, post_id, body, author_id, author_name, comment="", mentions=None, before=None):
	"""Notify only the @mentioned feed subscribers via P2P. `comment` is the
	mentioning comment, empty for the post itself. `mentions` is the ids the
	writer picked (mention_ids): when given, those subscribers alone are told,
	so two people of one name are told apart; when None, those named in the
	text are. `before` is, for an edit, the text and stored mentions column
	as they stood (mention_before): a subscriber the edit mentions is told
	only when it did not mention them before."""
	subscribers = mochi.db.rows(
		"select id, name from subscribers where feed=? and id!=?",
		feed_id, author_id)
	if not subscribers:
		return
	post = mochi.db.row("select body from posts where id=?", post_id)
	post_excerpt = (post.get("body") or "").strip()[:40] if post else ""
	excerpt = body.strip()[:80]
	fp = mochi.entity.fingerprint(feed_id)
	url = "/feeds/" + fp if fp else "/feeds"
	for sub in subscribers:
		if not mention_reaches(sub["id"], sub.get("name"), body, mentions):
			continue
		if before != None and mention_before(sub["id"], sub.get("name"), before, mentions):
			continue
		mochi.message.send(
			{"from": feed_id, "to": sub["id"], "service": "feeds", "event": "mention/notify"},
			{"post": post_id, "comment": comment, "title": post_excerpt, "excerpt": excerpt, "author": author_name, "url": url}
		)

# identifier(given) -> the id a post or comment the user writes takes: the one
# their client chose, so its optimistic copy stays in step and a resend finds
# what the first made, when it is in the shape this server mints; else a new
# one.
def identifier(given):
	if given and mochi.text.valid(given, "id"):
		return given
	return mochi.uid()

# creating_start(id) -> whether this call may make the create under id, which
# it then holds against a resend: core's claim (mochi.lock), tested and taken
# in one step and let go of when the call ends, however it ends. A resend
# whose first is still working is told to wait rather than answered before
# the first knows its outcome, or doing its work twice. False while another
# call holds it.
def creating_start(id):
	return mochi.lock.claim("creating/" + id)

# creating_race(id, point) ends the call where a test has a create under id
# die at point ("files", once its files are saved; "row", once its row is
# written), once for each id: "races/create" on a development server.
def creating_race(id, point):
	race_once("races/create", id, point)

# race_once(setting, id, point) ends the call at point where a test sets it
# as setting on a development server, once for each id. event_comment_add
# reads "races/comment": "early", before it has asked anything of a
# comment; "taken", once it has kept it, so its answer is lost.
def race_once(setting, id, point):
	if development(setting, "") != point or mochi.cache.age(setting + "/" + id) != None:
		return
	mochi.cache.write(setting + "/" + id, "1")
	development_raise(setting)

# kept(id, kind) -> the files a create under id that died after saving them
# kept, which a resend takes as its own: a set is saved whole or not at all,
# and a resend under the id sends the same files. Saving them again would
# give the item each twice, and clearing them could take the files of a twin
# sent alongside.
def kept(id, kind="object"):
	return attachment_list(id, kind=kind)

# post_repeat(id, feed, author) -> whether id names a post this author already
# made in this feed: a create sent again after its answer was lost.
def post_repeat(id, feed, author):
	return mochi.db.exists("select 1 from posts where id=? and feed=? and author=?", id, feed, author)

# comment_repeat(id, feed, post, subscriber) -> whether id names a comment this
# subscriber already left on this post: a create sent again after its answer
# was lost, answered as the first was rather than refused or made twice.
def comment_repeat(id, feed, post, subscriber):
	return mochi.db.exists("select 1 from comments where id=? and feed=? and post=? and subscriber=?", id, feed, post, subscriber)

# segment_valid(value) -> whether an id another server chose can stand as one
# segment of a request path: letters, digits, "_" and "-". Every client puts
# a comment's id into the paths it requests (the commenter's avatar is
# fetched from <feed>/-/<post>/<comment>/asset), so an id holding "/", "?",
# "#", "\" or ".." would aim the reader's request at another action. The
# comment-id shape only, wider than the uid shape: comment ids older servers
# minted are six characters. A post's id is checked as "id".
SEGMENT_CHARACTERS = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-"

def segment_valid(value):
	if type(value) != "string" or not value or len(value) > 100:
		return False
	for character in value.elems():
		if character not in SEGMENT_CHARACTERS:
			return False
	return True

# comment_create keeps a comment the user writes on a post: on a feed they
# own, kept and sent to the subscribers; on one they follow, sent to its
# owner, with a copy kept where they hold the post. It goes out wherever the
# post, or the comment it answers, is on another network (decision 31, as
# changed 2026-10-30). save(comment) keeps the comment's attachments;
# account is the one to answer from first where the user has several on a
# network; made is the replies already published, as a Bluesky app writes
# one; writer is the account an app wrote the comment as, which answers on
# its network; mentions is the ids the writer picked as mentioned
# (mention_ids), None from a client that sends none. Answers ({id, feed,
# post}, None) or (None, failure). A comment sent again under the id its
# writer's client chose is told to wait while the first is still under way
# (see post_create); each path answers it as the first was once that one has
# made it, and a comment made already is answered so at once.
def comment_create(feed_id, post_id, parent_id, user_id, user_name, body, anchor_input, account, input_id, save, made=None, writer="", mentions=None):
	chosen = bool(input_id) and identifier(input_id) == input_id
	if not chosen or comment_made(input_id, user_id):
		return comment_make(feed_id, post_id, parent_id, user_id, user_name, body, anchor_input, account, input_id, save, made, writer, mentions)
	if not creating_start(input_id):
		return None, (409, "errors.still_sending")
	return comment_make(feed_id, post_id, parent_id, user_id, user_name, body, anchor_input, account, input_id, save, made, writer, mentions)

# comment_made(id, user) -> whether id names a comment of the user's that is
# made: kept on a feed here, or taken by the owner of the feed it was sent
# to. A copy kept from a send the owner did not answer (pending) is not.
def comment_made(id, user):
	return mochi.db.exists("select 1 from comments where id=? and subscriber=? and pending=0", id, user)

# The transport failures of a send to a feed's owner that never reached the
# owner's handler, so the owner took nothing: the stream could not be opened
# (502), or the owner's server refused it before its handler ran, as an event
# it does not admit (404), for now (503), or as content too large to read
# (413). Any other, a 500 or 504, may have followed the owner taking it.
COMMENT_UNSENT = (404, 413, 502, 503)

# comment_make writes the comment comment_create has cleared to be made.
# Answers as comment_create does.
def comment_make(feed_id, post_id, parent_id, user_id, user_name, body, anchor_input, account, input_id, save, made, writer, mentions):
	# Get local feed data if available
	feed = None
	if feed_id and (mochi.text.valid(feed_id, "entity") or mochi.text.valid(feed_id, "fingerprint")):
		feed = feed_by_id(user_id, feed_id)

	# If feed exists locally AND we own it, handle locally
	if feed and owned(feed["id"]):
		feed_id = feed["id"]
		can_fanout = is_feed_owner(user_id, feed)

		if not check_access_user(user_id, feed_id, "comment"):
			return None, (403, "errors.access_denied")

		if not mochi.db.exists("select id from posts where id=? and feed=?", post_id, feed_id):
			return None, (404, "errors.post_not_found")

		# Only check parent exists if this is a reply to another comment (parent_id not empty)
		if parent_id and not mochi.db.exists("select id from comments where id=? and post=?", parent_id, post_id):
			return None, (404, "errors.parent_not_found")

		# A named anchor must be one of this post's own attachments; a
		# reference the post does not hold is an error, not a silent drop -
		# the client asked to anchor and would otherwise believe it had.
		anchor = comment_anchor(post_id, feed_id, anchor_input)
		if anchor_input and not anchor:
			return None, (400, "errors.attachment_not_found")

		uid = identifier(input_id)
		if identifier_held(uid):
			if input_id and comment_repeat(uid, feed_id, post_id, user_id):
				return {"id": uid, "feed": feed_visible(feed, is_feed_owner(user_id, feed)), "post": post_id}, None
			return None, (409, "errors.duplicate_id")

		now = mochi.time.now()
		# The files first, as a post's are (post_make).
		attachments = kept(uid, "comment") or save(uid)
		creating_race(uid, "files")
		mochi.db.execute("insert into comments (id, feed, post, parent, subscriber, name, body, created, attachment, mentions) values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
			uid, feed_id, post_id, parent_id, user_id, user_name, body, now, anchor, mention_stored(mentions))
		creating_race(uid, "row")
		mochi.db.commit.fire("comments", "insert", uid)

		# The replies from the commenter's own accounts, wherever the post or
		# the comment answered is on another network.
		copies = reply_publish(post_id, parent_id, uid, body, account, made, writer)

		set_post_updated(post_id)
		set_feed_updated(feed_id)

		# Broadcast to subscribers with attachment metadata
		comment_event = {"id": uid, "post": post_id, "parent": parent_id, "created": now,
			 "subscriber": user_id, "name": user_name, "body": body, "attachment": anchor}
		if attachments:
			comment_event["attachments"] = [{"id": att["id"], "name": att["name"], "size": att["size"], "content_type": att.get("type", ""), "score": att.get("score", 0), "created": att.get("created", now)} for att in attachments]
		if copies:
			comment_event["copies"] = copies
		if mentions != None:
			comment_event["mentions"] = mentions
		if can_fanout:
			broadcast_event(feed_id, "comment/create", comment_event, user_id)
			if body:
				notify_mentions(feed_id, post_id, body, user_id, user_name, uid, mentions)

		# comment/create WebSocket notification is fired by the commit hook
		# above (see mochi.db.commit.fire / on_db_commit).

		follow(feed["id"], post_id)
		return {"id": uid, "feed": feed_visible(feed, is_feed_owner(user_id, feed)), "post": post_id}, None

	# Subscribed feed or remote feed - forward via P2P to owner
	# Use feed ID from local record if available, otherwise resolve from input
	target_feed_id = feed["id"] if feed else resolve_feed_id(feed_id)
	
	if not target_feed_id or not mochi.text.valid(target_feed_id, "entity"):
		# Could not resolve to valid entity ID
		return None, (404, "errors.feed_not_found")

	if not mochi.text.valid(post_id, "id"):
		return None, (400, "errors.invalid_post_id")

	# Generate comment ID locally (similar to forums pattern). A comment sent
	# again whose copy is here already, kept by a send the owner did not
	# answer, goes to the owner again: the owner holds the comment, or not,
	# and answers a repeat with what it holds.
	uid = identifier(input_id)
	own = identifier_held(uid)
	if own and not (input_id and comment_repeat(uid, target_feed_id, post_id, user_id)):
		return None, (409, "errors.duplicate_id")
	now = mochi.time.now()

	# The anchor is forwarded for the OWNER to judge against the post's rows;
	# locally it is only kept if the subscriber's copy of the post holds it,
	# so a mistyped id never renders as a chip here either.
	anchor = comment_anchor(post_id, target_feed_id, anchor_input)

	# The files are saved first: the owner pulls their bytes from this server
	# once it has taken the comment, and its fetch responder finds the feed
	# through the comment row - so a subscriber who holds the post writes that
	# row before asking, marked pending until the owner answers. The row
	# references the feed and post rows, which a viewer who never subscribed
	# does not hold - the insert failed the foreign key and the request was
	# never sent - and an owner who refuses must leave no copy behind, so a
	# refusal deletes it again.
	# A resend after a lost answer finds the files the first attempt kept for
	# the owner to pull: they are sent again as they are, not saved a second
	# time. What that attempt made, its files and its copy here, may be the
	# comment the owner took: a resend that does not reach the owner leaves
	# them as they are.
	earlier = kept(uid, "comment")
	attachments = earlier or save(uid)
	creating_race(uid, "files")
	held = bool(feed) and mochi.db.exists("select id from posts where id=? and feed=?", post_id, target_feed_id)
	if held:
		mochi.db.execute("insert or ignore into comments ( id, feed, post, parent, subscriber, name, body, created, attachment, mentions, pending ) values ( ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1 )",
			uid, target_feed_id, post_id, parent_id, user_id, user_name, body, now, anchor, mention_stored(mentions))

	# Send comment to feed owner with attachment metadata. The replies it
	# goes out as from the commenter's own accounts (decision 31) are made
	# once the owner has taken it (schedule_comment_replies), so the owner's
	# answer waits on no other network, and none is made for a comment the
	# owner refuses; those an app made already (made) go with it.
	submit_data = {"id": uid, "post": post_id, "parent": parent_id, "body": body, "name": user_name, "attachment": anchor_input}
	if attachments:
		submit_data["attachments"] = [{"id": att["id"], "name": att["name"], "size": att["size"], "content_type": att.get("type", ""), "score": att.get("score", 0), "created": att.get("created", now)} for att in attachments]
	copies = replies_made(uid, made)
	if copies:
		submit_data["copies"] = copies
	# The people picked as mentioned, for the owner to tell (an owner that
	# predates them ignores the field and matches by name).
	if mentions != None:
		submit_data["mentions"] = mentions

	# Use the stream request/response path here instead of message.send.
	# In some remote-view contexts the request is handled outside the subscriber's
	# local user ownership context, which makes message.send reject the "from"
	# entity with "invalid from header".
	response = mochi.remote.request(target_feed_id, "feeds", "comment/add", submit_data)
	if response.get("error"):
		mochi.log.info("comment_create: remote request failed: %s", response.get("error"))
		# No answer came once the request had gone (504), or the owner's
		# handler failed part way (500): the owner may have taken the comment.
		# All of it stays, the copy here pending, for a resend to settle with
		# the owner; so does what an earlier send kept when this one never
		# reached the owner's handler (COMMENT_UNSENT).
		if response.get("transport") and (response.get("code") not in COMMENT_UNSENT or own or earlier):
			return None, remote_failure(response, 502)
		# The owner refused it, having first looked for it as a resend of one
		# it holds (event_comment_add), so it holds none of it: the files, the
		# replies and the copy here go together, an earlier send's as well.
		# Or this send, the first, never reached the owner's handler.
		attachment_clear(uid, kind="comment")  # attachment-ok: the user's own comment, which the owner does not hold, unwound
		reply_delete(uid)
		mochi.db.execute("delete from comments where id=? and feed=? and subscriber=?", uid, target_feed_id, user_id)
		return None, remote_failure(response, 502)

	# The local copy is the one a subscriber sees: the owner's comment/create
	# broadcast is excluded from the commenter. Taken by the owner, it is no
	# longer pending.
	if held or own:
		mochi.db.execute("update comments set pending=0 where id=? and feed=? and subscriber=?", uid, target_feed_id, user_id)
		mochi.db.commit.fire("comments", "update" if own else "insert", uid)
		follow(target_feed_id, post_id)
		comment_replies_book(uid, account, writer, made)

	return {"id": uid, "feed": target_feed_id, "post": post_id}, None

# replies_made(comment_id, made) -> the copies of a comment an app made
# already on another network (as a Bluesky app writes one), kept as the
# comment's, as its event carries them.
def replies_made(comment_id, made):
	entries = []
	for entry in made or []:
		replies_record(comment_id, entry["account"], entry)
		entries.append({"address": entry["address"], "network": entry["network"], "remote": entry["remote"], "url": entry.get("url", "")})
	return entries

# comment_replies_book books the replies a comment the user sent to a feed
# held elsewhere goes out as on other networks (schedule_comment_replies),
# once the feed's owner has taken it.
def comment_replies_book(comment_id, account, writer, made):
	mochi.schedule.after("schedule_comment_replies", {"comment": comment_id, "account": account or "", "writer": writer or "", "made": made or []}, 0)

# schedule_comment_replies makes the replies a comment the feed's owner has
# taken goes out as from the commenter's accounts, wherever the post or the
# comment answered is on another network (reply_publish), and tells the
# owner of them (comment/copies/submit), who holds them back until each copy
# confirms the claim, as for those a comment carries. A step that dies part
# way is followed by its lease run; each network keys a reply on the comment
# and the account, so none is made twice.
def schedule_comment_replies(e):
	if e.source != "schedule":
		return
	comment_id = e.data.get("comment", "")
	comment = mochi.db.row("select * from comments where id=?", comment_id) if type(comment_id) == "string" and comment_id else None
	if not comment or comment.get("pending") or owned(comment["feed"]):
		return
	lease = None
	if not e.data.get("retry"):
		lease = mochi.schedule.after("schedule_comment_replies", dict(e.data, retry=True), development("publish/lease", PUBLISH_LEASE))
	made = e.data.get("made") if listlike(e.data.get("made")) else []
	made = [m for m in made if type(m) == "dict" and type(m.get("account")) == "string" and type(m.get("address")) == "string" and type(m.get("remote")) == "string"]
	copies = reply_publish(comment["post"], comment.get("parent", "") or "", comment_id, comment["body"], str(e.data.get("account", "") or ""), made, str(e.data.get("writer", "") or ""))
	if copies:
		mochi.message.send(headers(e.user.identity.id, comment["feed"], "comment/copies/submit"), {"comment": comment_id, "copies": copies})
	if lease:
		mochi.schedule.cancel(lease.id)

# The copies of a comment a subscriber's server made on other networks once
# this feed had taken the comment (schedule_comment_replies): claims, as the
# copies a comment carries are (event_comment_add), told to the subscribers
# as each copy confirms it.
def event_comment_copies_submit(e):
	user_id = e.user.identity.id if e.user and e.user.identity else None
	feed_id = e.header("to")
	commenter_id = e.header("from")
	# Core hands a submit only to the owner of "to".
	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		return
	comment_id = e.content("comment")
	if not mochi.text.valid(comment_id, "id"):
		return
	if not mochi.db.exists("select 1 from comments where id=? and feed=? and subscriber=?", comment_id, feed_data["id"], commenter_id):
		return
	# Bounded across every send, as one comment event's claims are.
	room = copies_maximum - mochi.db.row("select count(*) as total from replies where comment=?", comment_id)["total"]
	copies = e.content("copies")
	if room <= 0 or not listlike(copies):
		return
	claims = replies_store(comment_id, list(copies)[:room])
	waiting = []
	for c in claims:
		if reply_claimed(dict(c, comment=comment_id), {"feed": feed_data["id"], "id": comment_id}):
			reply_vouch(feed_data["id"], comment_id, c["remote"])
		else:
			waiting.append(c)
	reply_book(comment_id, commenter_id, waiting)

def action_comment_create(a):
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return
    if not a.user.identity or not a.user.identity.id:
        a.error.label(403, "errors.identity_required")
        return
    user_id = a.user.identity.id

    feed_id = a.input("feed")
    post_id = a.input("post")
    parent_id = a.input("parent") or ""
    body = a.input("body")
    # An optional anchor: the id of one of the post's attachments this
    # comment is about. Resolved against the post's rows below.
    anchor_input = a.input("attachment") or ""

    if not mochi.text.valid(body, "text"):
        a.error.label(400, "errors.invalid_body")
        return

    # A file that cannot be saved is refused before anything is begun.
    if not attachment_fits(a):
        a.error.label(413, "errors.upload_too_large")
        return

    result, failure = comment_create(feed_id, post_id, parent_id, user_id, a.user.identity.name, body, anchor_input, a.input("account", ""), a.input("id"), lambda comment: attachment_save(a, comment, kind="comment"), mentions=mention_ids(a.input("mentions")))
    if failure:
        fail(a, failure)
        return
    return {"data": result}

# Edit a comment (author only)
# comment_edit changes a comment the user wrote: on a feed they own, here
# and for the subscribers; on one they follow, asked of its owner, with the
# copy here changed at once. post_input names the comment's post where no
# copy is held. Answers (result, None) or (None, failure).
# comment_edit rewrites the user's comment: on a feed they own, here, sent
# to the subscribers and told to the subscribers it newly mentions; on one
# they follow, asked of its owner. mentions is the ids the edit's client
# picked (mention_ids), None from one that sends none.
def comment_edit(feed_id, comment_id, post_input, user_id, body, mentions=None):
	info = feed_by_id(user_id, feed_id)
	if not info:
		return None, (404, "errors.feed_not_found")

	if owned(info["id"]):
		# Local feed - verify comment author
		row = mochi.db.row("select * from comments where id=? and feed=?", comment_id, info["id"])
		if not row:
			return None, (404, "errors.comment_not_found")
		if row["subscriber"] != user_id:
			return None, (403, "errors.not_allowed")

		now = mochi.time.now()
		mochi.db.execute("update comments set body=?, edited=? where id=?", body, now, comment_id)
		if mentions != None:
			mochi.db.execute("update comments set mentions=? where id=?", mention_stored(mentions), comment_id)
		mochi.db.commit.fire("comments", "update", comment_id)
		set_post_updated(row["post"])
		set_feed_updated(info["id"])
		reply_update(comment_id, body)

		if is_feed_owner(user_id, info):
			edit_event = {"comment": comment_id, "post": row["post"], "body": body, "edited": now}
			if mentions != None:
				edit_event["mentions"] = mentions
			broadcast_event(info["id"], "comment/edit", edit_event, user_id)
			if body:
				notify_mentions(info["id"], row["post"], body, user_id, row["name"], comment_id, mentions, mention_past(row))

		# comment/edit WebSocket notification is fired by the commit hook
		# above (see mochi.db.commit.fire / on_db_commit).

		return {"success": True}, None

	else:
		# Subscriber - send edit request to feed owner via P2P
		# Try to find comment locally (may exist if synced, or may not if only remote)
		row = mochi.db.row("select * from comments where id=? and feed=?", comment_id, info["id"])
		if row:
			# Have local copy - verify author
			if row["subscriber"] != user_id:
				return None, (403, "errors.not_allowed")
			# Update locally for optimistic UI
			now = mochi.time.now()
			mochi.db.execute("update comments set body=?, edited=? where id=?", body, now, comment_id)
			if mentions != None:
				mochi.db.execute("update comments set mentions=? where id=?", mention_stored(mentions), comment_id)
			mochi.db.commit.fire("comments", "update", comment_id)
			post_id = row["post"]
			reply_update(comment_id, body)
		else:
			# No local copy - get post_id from URL path
			post_id = post_input
			if not post_id:
				return None, (400, "errors.post_id_required")

		# Send edit request to feed owner (they verify authorization)
		submit = {"comment": comment_id, "post": post_id, "body": body}
		if mentions != None:
			submit["mentions"] = mentions
		mochi.message.send(headers(user_id, info["id"], "comment/edit/submit"), submit)

		return {"success": True}, None

def action_comment_edit(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed_id = a.input("feed")
	comment_id = a.input("comment")
	body = a.input("body")

	if not mochi.text.valid(body, "text"):
		a.error.label(400, "errors.invalid_body")
		return

	result, failure = comment_edit(feed_id, comment_id, a.input("post"), user_id, body, mention_ids(a.input("mentions")))
	if failure:
		fail(a, failure)
		return
	return {"data": result}

# Delete a comment (author or feed owner)
# comment_delete deletes a comment the user wrote, or one in a feed they
# manage, with the replies to it: on a feed they own, here and for the
# subscribers; on one they follow, asked of its owner. Answers (result,
# None) or (None, failure).
def comment_delete(feed_id, comment_id, post_input, user_id):
	info = feed_by_id(user_id, feed_id)
	if not info:
		return None, (404, "errors.feed_not_found")

	if owned(info["id"]):
		# Local feed - verify author or feed owner
		row = mochi.db.row("select * from comments where id=? and feed=?", comment_id, info["id"])
		if not row:
			return None, (404, "errors.comment_not_found")
		if row["subscriber"] != user_id and not check_access_user(user_id, info["id"], "manage"):
			return None, (403, "errors.not_allowed")

		post_id = row["post"]
		delete_comment_tree(comment_id, True)
		set_post_updated(post_id)
		set_feed_updated(info["id"])

		if is_feed_owner(user_id, info):
			broadcast_event(info["id"], "comment/delete", {"comment": comment_id, "post": post_id}, user_id)

		# Send WebSocket notification for real-time UI updates (to owner and all subscribers)
		broadcast_websocket(info["id"], {"type": "comment/delete", "feed": info["id"], "post": post_id, "comment": comment_id, "sender": user_id})

		return {"success": True}, None

	else:
		# Subscriber - send delete request to feed owner via P2P
		# Try to find comment locally (may exist if synced, or may not if only remote)
		row = mochi.db.row("select * from comments where id=? and feed=?", comment_id, info["id"])
		if row:
			# Have local copy - verify author
			if row["subscriber"] != user_id:
				return None, (403, "errors.not_allowed")
			post_id = row["post"]
			# Delete locally for optimistic UI
			delete_comment_tree(comment_id, True)
		else:
			# No local copy - get post_id from URL path
			post_id = post_input
			if not post_id:
				return None, (400, "errors.post_id_required")

		# Send delete request to feed owner (they verify authorization)
		mochi.message.send(
			headers(user_id, info["id"], "comment/delete/submit"),
			{"comment": comment_id, "post": post_id}
		)

		return {"success": True}, None

def action_comment_delete(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed_id = a.input("feed")
	comment_id = a.input("comment")

	result, failure = comment_delete(feed_id, comment_id, a.input("post"), user_id)
	if failure:
		fail(a, failure)
		return
	return {"data": result}

# Proxy a comment author's asset from the people service. Includes both binary
# slots (avatar/banner/favicon) and JSON metadata (style/information) so the
# frontend can render a complete person card for remote commenters.
def action_comment_asset(a):
	asset = a.input("asset")
	if asset not in ("avatar", "banner", "favicon", "style", "information"):
		a.error.label(404, "errors.unknown_asset")
		return
	# Public route - gate on view access first. Without it, knowing a comment id
	# confirmed that identity participated in a private feed.
	feed = get_feed(a)
	if not feed or not check_access(a, feed["id"], "view"):
		a.error.label(403, "errors.access_denied")
		return
	# Bind the comment to the route feed: comment ids are caller-supplied, so an
	# unbound lookup would resolve comments on private feeds. A comment on a
	# followers-only post names its commenter only to those who may see it.
	row = mochi.db.row("select subscriber from comments where id=? and feed=?", a.input("comment"), feed["id"])
	viewer = a.user.identity.id if a.user else None
	if row and not post_viewable(feed["id"], a.input("comment"), "comment", viewer, viewer_subscribed(viewer, feed["id"], True)):
		row = None
	subscriber = row["subscriber"] if row else ""
	# A person on another network has no Mochi server to stream from: their
	# avatar is fetched from where their network keeps it by this server.
	if subscriber and not mochi.text.valid(subscriber, "entity"):
		if asset == "avatar" and hasattr(mochi.account, "picture"):
			person_picture(a, subscriber)
			return
		# A core from before mochi.account.picture: the browser is sent to the
		# address the person's server names.
		found = mochi.account.resolve(subscriber) if asset == "avatar" else None
		if found and safe_link(found.get("avatar", "")):
			a.header("Cache-Control", "private, max-age=300")
			a.redirect(found["avatar"])
			return
		a.error.label(404, "errors.asset_not_set", asset=asset, log=False)
		return
	return asset_serve(a, subscriber, "people", asset)

# How long a person's avatar fetched from their network is served from the
# cache before it is fetched again.
PERSON_PICTURE_AGE = 86400

# How long a failed fetch of a person's avatar keeps it from being fetched
# again: a copy already held is served meanwhile.
PERSON_PICTURE_FAILED = 3600

def person_picture(a, person):
	"""Serve the avatar of a person on another network, which this server
	fetches (mochi.account.picture) and keeps in the cache: a reader's browser
	that loaded it from the person's server would tell that server who read
	the feed and when. A copy older than PERSON_PICTURE_AGE is fetched again,
	and served still where the fetch fails. A fetch that failed is not tried
	again for PERSON_PICTURE_FAILED: the route is public, and each try is a
	lookup and a transfer of up to 4 MB. Only a signed-in caller's failure
	is kept: an anonymous request runs on the owner's storage under core's
	budget for strangers, so a visitor who had spent their share would
	otherwise keep the picture from the owner and every reader for that
	time. The caller has authorised the request."""
	entry = "person/" + mochi.crypto.hash.sha256(person) + "/avatar"
	kind = mochi.cache.read(entry + ".type", maximum=100)
	age = mochi.cache.age(entry + ".type")
	if kind and age != None and age < PERSON_PICTURE_AGE and a.write.cache(entry, str(kind)):
		return
	failed = mochi.cache.age(entry + ".failed")
	if failed == None or failed >= PERSON_PICTURE_FAILED:
		answer = mochi.account.picture(person)
		fetched = person_picture_type(answer)
		if fetched and mochi.cache.write(entry, answer["body"]) != None:
			# The type is kept only once the picture is, so a type found is a
			# picture cached.
			mochi.cache.write(entry + ".type", fetched)
			kind = fetched
		elif a.user:
			mochi.cache.write(entry + ".failed", "")
	if kind and a.write.cache(entry, str(kind)):
		return
	a.error.label(404, "errors.asset_not_set", asset="avatar", log=False)

# person_picture_type(answer) -> string: the type a picture mochi.account.picture
# answered is kept and served as: the type core gives where it names an image
# other than SVG, which covers every raster type core reads, AVIF and HEIF
# among them; else what its bytes are; "" where there is no picture to serve.
def person_picture_type(answer):
	if type(answer) != "dict" or not answer.get("body"):
		return ""
	given = answer.get("type")
	if type(given) == "string" and len(given) <= 100 and given.startswith("image/") and given != "image/svg+xml":
		return given
	sniffed = attachment_sniff(answer["body"])
	if sniffed.startswith("image/") and sniffed != "image/svg+xml":
		return sniffed
	return ""

# Helper to recursively delete a comment and its replies
def delete_comment_tree(comment_id, withdraw=False):
	"""Delete a comment and its replies, with what each holds: attachments,
	reactions, and the replies it went out as or was claimed as on other
	networks, with their confirmations, which a comment later given its id
	must not inherit. With withdraw, as the user deleting their own comment,
	the replies their accounts made are withdrawn from the networks too
	(reply_delete)."""
	children = mochi.db.rows("select id from comments where parent=?", comment_id)
	for child in children:
		delete_comment_tree(child["id"], withdraw)
	if withdraw:
		reply_delete(comment_id)
	else:
		mochi.db.execute("delete from replies where comment=?", comment_id)
		mochi.db.execute("delete from confirmations where comment=?", comment_id)
	attachments = attachment_list(comment_id, kind="comment")
	for att in attachments:
		attachment_delete(att["id"])  # attachment-ok: callers delete a comment the deleter may, or one its sender withdrew
	mochi.db.execute("delete from reactions where comment=?", comment_id)
	mochi.db.execute("delete from comments where id=?", comment_id)

def action_post_image(a):
	feed_id = a.input("feed", "")
	post_id = a.input("post", "")
	if not feed_id or not post_id:
		return a.json({"image": ""})

	# Resolve the feed (id or fingerprint). Owned private feeds require view access
	# before exposing the image, mirroring serve_attachment; subscribed feeds
	# carry owner-enforced data locally.
	feed_row = feed_find(feed_id)
	if not feed_row:
		return a.json({"image": ""})
	# View access for owned feeds and replicas. Never gate on server/privacy
	# columns: subscribe leaves privacy at its 'public' default on every replica.
	if not check_access(a, feed_row["id"], "view"):
		a.error.label(403, "errors.feed_is_private")
		return

	post = mochi.db.row("select data from posts where id=? and feed=?", post_id, feed_row["id"])
	viewer = a.user.identity.id if a.user else None
	if not post or not post_viewable(feed_row["id"], post_id, "post", viewer, viewer_subscribed(viewer, feed_row["id"], True)):
		return a.json({"image": ""})

	data = json.decode(post["data"], None) or {} if post["data"] else {}
	rss = data.get("rss") if type(data) == "dict" else None
	if type(rss) != "dict":
		return a.json({"image": ""})

	# The article's og:image was looked up as the post was stored
	# (ingest_rss_items); a view only reads it. Only a web address: one stored
	# before images were checked may be a path.
	return a.json({"image": safe_link(rss.get("image", ""))})

def link_server(link):
	"""A link's host, as a url: grant names it, or '' for a link without one."""
	parts = link.split("/")
	if len(parts) < 3 or not parts[2]:
		return ""
	return parts[2].split("@")[-1].split(":")[0].lower()

def link_reachable(link):
	"""Whether the app holds the grant to fetch from a link's host."""
	server = link_server(link)
	return bool(server) and mochi.permission.check("url:" + server)

# post_react sets or takes back the user's reaction to a post: on a feed
# they own, here and for the subscribers; on one they follow, sent to its
# owner, with the copy here changed at once. account is the account a like
# of a post from another network goes out from. Answers (result, None) or
# (None, failure).
def post_react(feed_id, post_id, user_id, user_name, reaction, account):
	# Get local feed data if available
	feed = None
	if feed_id and (mochi.text.valid(feed_id, "entity") or mochi.text.valid(feed_id, "fingerprint")):
		feed = feed_by_id(user_id, feed_id)

	# If feed exists locally AND we own it, handle reaction locally
	if feed and owned(feed["id"]):
		feed_id = feed["id"]
		can_fanout = is_feed_owner(user_id, feed)

		post_data = mochi.db.row("select * from posts where id=? and feed=?", post_id, feed_id)
		if not post_data:
			return None, (404, "errors.post_not_found")

		# Check access for react permission
		if not check_access_user(user_id, feed_id, "react"):
			return None, (403, "errors.access_denied")

		post_reaction_set(post_data, user_id, user_name, reaction)
		update_interests_from_reaction(post_id, reaction)
		# A like of a post from another network goes out from the user's
		# hosted account there, taken back with the reaction.
		like_publish(post_data, reaction, account)

		# Broadcast to subscribers
		if can_fanout:
			broadcast_event(feed_id, "post/react",
				{"feed": feed_id, "post": post_id, "subscriber": user_id,
				 "name": user_name, "reaction": reaction}, user_id)

		# Send WebSocket notification for real-time UI updates
		mochi.log.debug("feeds.action_post_react local websocket type=react/post feed=%s post=%s sender=%s reaction=%s", feed_id, post_id, user_id, reaction)
		broadcast_websocket(feed_id, {"type": "react/post", "feed": feed_id, "post": post_id, "sender": user_id})

		return {"feed": feed_visible(feed, is_feed_owner(user_id, feed)), "id": post_id, "reaction": reaction}, None

	# Subscribed feed or remote feed - forward via P2P to owner
	target_feed_id = feed["id"] if feed else resolve_feed_id(feed_id)
	
	if not target_feed_id or not mochi.text.valid(target_feed_id, "entity"):
		# Could not resolve to valid entity ID
		return None, (404, "errors.feed_not_found")

	if not mochi.text.valid(post_id, "id"):
		return None, (400, "errors.invalid_post_id")

	# The local copy is optimistic and only possible when this side holds the
	# post: the row references the feed and post rows, and a viewer who never
	# subscribed has neither. The owner's copy is the record.
	if feed and mochi.db.exists("select id from posts where id=? and feed=?", post_id, target_feed_id):
		if reaction:
			mochi.db.execute("replace into reactions ( feed, post, subscriber, name, reaction ) values ( ?, ?, ?, ?, ? )",
				target_feed_id, post_id, user_id, user_name, reaction)
		else:
			mochi.db.execute("delete from reactions where feed=? and post=? and comment='' and subscriber=?",
				target_feed_id, post_id, user_id)
		update_interests_from_reaction(post_id, reaction)

	# Send WebSocket notification for real-time UI updates on subscriber's side
	mochi.log.debug("feeds.action_post_react remote websocket type=react/post feed=%s post=%s sender=%s reaction=%s", target_feed_id, post_id, user_id, reaction)
	broadcast_websocket(target_feed_id, {"type": "react/post", "feed": target_feed_id, "post": post_id, "sender": user_id})

	# Send reaction to feed owner using mochi.message.send (fire-and-forget)
	# Use user's identity directly in 'from' field (not via headers helper)
	# Capture result to prevent any error from propagating and aborting the action.
	send_result = mochi.message.send(
		{"from": user_id, "to": target_feed_id, "service": "feeds", "event": "post/react/submit"},
		{"post": post_id, "reaction": reaction if reaction else "none", "name": user_name}
	)
	if send_result:
		mochi.log.debug("post_react: P2P send result: %s", send_result)

	return {"feed": target_feed_id, "post": post_id, "reaction": reaction}, None

def action_post_react(a):
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return
    user_id = a.user.identity.id

    feed_id = a.input("feed")
    post_id = a.input("post")
    reaction_input = a.input("reaction")
    mochi.log.debug("feeds.action_post_react start feed=%s post=%s reaction_input=%s user=%s", feed_id, post_id, reaction_input, user_id)


    result = is_reaction_valid(reaction_input)
    if not result["valid"]:
        a.error.label(400, "errors.invalid_reaction")
        return
    reaction = result["reaction"]

    result, failure = post_react(feed_id, post_id, user_id, a.user.identity.name, reaction, a.input("account", ""))
    if failure:
        fail(a, failure)
        return
    return {"data": result}

# comment_react is post_react for a comment.
# comment_react is post_react's counterpart for a comment: account is the
# account a like of a comment from another network goes out from.
def comment_react(feed_id, comment_id, user_id, user_name, reaction, account=""):
	# Get local feed data if available
	feed = None
	if feed_id and (mochi.text.valid(feed_id, "entity") or mochi.text.valid(feed_id, "fingerprint")):
		feed = feed_by_id(user_id, feed_id)

	# If feed exists locally AND we own it, handle reaction locally
	if feed and owned(feed["id"]):
		feed_id = feed["id"]
		can_fanout = is_feed_owner(user_id, feed)

		comment_data = mochi.db.row("select * from comments where id=? and feed=?", comment_id, feed_id)
		if not comment_data:
			return None, (404, "errors.comment_not_found")

		# Check access for react permission
		if not check_access_user(user_id, feed_id, "react"):
			return None, (403, "errors.access_denied")

		comment_reaction_set(comment_data, user_id, user_name, reaction)
		# A like of a comment from another network goes out from the user's
		# hosted account there, taken back with the reaction.
		comment_like_publish(comment_data, reaction, account)

		# Broadcast to subscribers
		if can_fanout:
			broadcast_event(feed_id, "comment/react",
				{"feed": feed_id, "post": comment_data["post"], "comment": comment_id,
				 "subscriber": user_id, "name": user_name, "reaction": reaction}, user_id)

		# Send WebSocket notification for real-time UI updates
		broadcast_websocket(feed_id, {"type": "react/comment", "feed": feed_id, "post": comment_data["post"], "comment": comment_id, "sender": user_id})

		return {"feed": feed, "post": comment_data["post"], "comment": comment_id, "reaction": reaction}, None

	# Subscribed feed or remote feed - forward via P2P to owner
	target_feed_id = feed["id"] if feed else resolve_feed_id(feed_id)
	
	if not target_feed_id or not mochi.text.valid(target_feed_id, "entity"):
		# Could not resolve to valid entity ID
		return None, (404, "errors.feed_not_found")

	# One path segment (segment_valid): the id lands in the reactions table,
	# rides the websocket and P2P send, and every client puts it in a request
	# path. Not the uid shape - existing comment ids predate it.
	if not segment_valid(comment_id):
		return None, (400, "errors.invalid_comment_id")

	# Get post_id for the comment (needed for WebSocket notification)
	comment_row = mochi.db.row("select post from comments where id=?", comment_id)
	post_id_for_ws = comment_row["post"] if comment_row else ""

	# The local copy is optimistic and only possible when this side holds the
	# comment: the row references the feed and post rows.
	if feed and comment_row:
		if reaction:
			mochi.db.execute("replace into reactions ( feed, post, comment, subscriber, name, reaction ) values ( ?, ?, ?, ?, ?, ? )",
				target_feed_id, post_id_for_ws, comment_id, user_id, user_name, reaction)
		else:
			mochi.db.execute("delete from reactions where feed=? and comment=? and subscriber=?",
				target_feed_id, comment_id, user_id)

	# Send WebSocket notification for real-time UI updates on subscriber's side
	broadcast_websocket(target_feed_id, {"type": "react/comment", "feed": target_feed_id, "post": post_id_for_ws, "comment": comment_id, "sender": user_id})

	# Send reaction to feed owner using mochi.message.send (fire-and-forget)
	# Use user's identity directly in 'from' field (not via headers helper)
	# Capture result to prevent any error from propagating and aborting the action.
	send_result = mochi.message.send(
		{"from": user_id, "to": target_feed_id, "service": "feeds", "event": "comment/react/submit"},
		{"comment": comment_id, "post": post_id_for_ws, "reaction": reaction if reaction else "none", "name": user_name}
	)
	if send_result:
		mochi.log.debug("comment_react: P2P send result: %s", send_result)

	return {"feed": target_feed_id, "comment": comment_id, "reaction": reaction}, None

def action_comment_react(a):
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return
    if not a.user.identity or not a.user.identity.id:
        a.error.label(403, "errors.identity_required")
        return
    user_id = a.user.identity.id

    feed_id = a.input("feed")
    comment_id = a.input("comment")
    reaction_input = a.input("reaction")
    
    result = is_reaction_valid(reaction_input)
    if not result["valid"]:
        a.error.label(400, "errors.invalid_reaction")
        return
    reaction = result["reaction"]

    result, failure = comment_react(feed_id, comment_id, user_id, a.user.identity.name, reaction, a.input("account", ""))
    if failure:
        fail(a, failure)
        return
    return {"data": result}

# Access control actions

# List access rules for a feed
def action_access_list(a):
    feed = get_feed(a)
    if not feed:
        a.error.label(404, "errors.feed_not_found")
        return

    if not feed_managed(a, feed):
        a.error.label(403, "errors.access_denied")
        return

    # Get owner - if we own this entity, use current user's info
    owner = None
    if owned(feed["id"]):
        if a.user and a.user.identity:
            owner = {"id": a.user.identity.id, "name": a.user.identity.name}

    resource = "feed/" + feed["id"]
    rules = access_fold(mochi.access.list.resource(resource))

    # Resolve names for rules and mark owner
    filtered_rules = []
    for rule in rules:
        subject = rule.get("subject", "")
        # Mark owner rules
        if owner and subject == owner.get("id"):
            rule["owner"] = True
        # Resolve names for non-special subjects
        if subject and subject not in ("*", "+") and not subject.startswith("#"):
            if subject.startswith("@"):
                # Look up group name
                group_id = subject[1:]  # Remove @ prefix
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

# Set access level for a subject
# Levels: "comment" (can comment, react, view), "react" (can react, view),
#         "view" (can view only), "none" (explicitly blocked)
# This revokes any existing rules for the subject first, then sets the new level.
def action_access_set(a):
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return

    feed = get_feed(a)
    if not feed:
        a.error.label(404, "errors.feed_not_found")
        return

    if not feed_managed(a, feed):
        a.error.label(403, "errors.access_denied")
        return

    subject = a.input("subject")
    level = a.input("level")

    if not subject:
        a.error.label(400, "errors.subject_required")
        return
    if len(subject) > 255:
        a.error.label(400, "errors.subject_too_long")
        return
    # A role (#user, #administrator) is one of core's tiers that
    # access_decided cannot see, since an app cannot read a person's role:
    # a cap on one would refuse a subscriber through core and then let the
    # implicit subscriber grant in anyway. No client offers one; a rule
    # already stored can still be revoked.
    if subject.startswith("#"):
        a.error.label(400, "errors.invalid_subject")
        return

    if not level:
        a.error.label(400, "errors.level_required")
        return

    if level not in ["view", "react", "comment", "none"]:
        a.error.label(400, "errors.invalid_level")
        return

    resource = "feed/" + feed["id"]
    granter = a.user.identity.id

    # The owner's rules are not a level: re-levelling them would take away
    # their * row, and with it every management action that could put it back.
    entity = mochi.entity.info(feed["id"])
    owner = entity.get("creator", "") if entity else ""
    if subject == owner:
        a.error.label(400, "errors.cannot_remove_owner")
        return

    # Whether the grant gives a person something they could not already do,
    # read before the old rules go: only that is worth telling them.
    news = mochi.text.valid(subject, "entity") and level != "none" and not check_event_access(subject, feed["id"], level)

    # The level as a ceiling, "none" a deny of every level.
    access_ceiling(subject, resource, level, granter)
    if level == "none":
        # The rules bind this server's checks; a subscriber reads their own
        # host's copy, which only a removal reaches.
        if mochi.db.exists("select 1 from subscribers where feed=? and id=?", feed["id"], subject):
            subscriber_drop(feed["id"], subject)

    # Tell them, on their own server, so an invitee to a private feed can find
    # it: it is not in the directory. Where they subscribe to another feed of
    # the owner's, it is told through that feed too, which their server
    # holds, so it is told however many notices strangers have raised there
    # (event_access_relayed); the two are one notice there.
    if news:
        grant = {"level": level, "name": feed["name"], "grant": mochi.uid()}
        mochi.message.send(
            {"from": feed["id"], "to": subject, "service": "feeds", "event": "access/granted"},
            grant
        )
        relay = access_relay(feed["id"], subject)
        if relay:
            mochi.message.send(
                {"from": relay, "to": subject, "service": "feeds", "event": "access/relayed"},
                dict(grant, feed=feed["id"])
            )

    return {"data": {"success": True}}

# access_relay(feed_id, person) -> another feed of this user's own that the
# person subscribes to, for a grant in the feed to be told through
# (event_access_relayed), or None where they subscribe to none.
def access_relay(feed_id, person):
    for row in mochi.db.rows("select feed from subscribers where id=? and feed!=? limit 100", person, feed_id) or []:
        if owned(row["feed"]):
            return row["feed"]
    return None

# subscriber_drop takes a subscriber off a feed this user owns: the roster and
# their reactions, the fan-out list, the replay record, and their own host's
# copy - the "deleted" event tears down exactly the sender's feed there, which
# is what a removed subscriber must see. Access rules stay the caller's.
def subscriber_drop(feed_id, subscriber_id):
    mochi.db.execute("delete from reactions where feed=? and subscriber=?", feed_id, subscriber_id)
    mochi.db.execute("delete from subscribers where feed=? and id=?", feed_id, subscriber_id)
    # Dropping them from the fan-out list stops new posts but not replay: core
    # keeps a subscription record so a lagging subscriber can resync, and it
    # lives on the log's own clock. Without this a removed member could still
    # pull posts made after they were removed.
    mochi.broadcast.subscriber.remove(feed_id, subscriber_id)
    mochi.db.execute("update feeds set subscribers = (select count(*) from subscribers where feed=?) where id=?", feed_id, feed_id)
    # The reason lets their host show and notify a removal rather than a
    # deletion; a host on an older release ignores it and still purges.
    mochi.message.send(headers(feed_id, subscriber_id, "deleted"), {"feed": feed_id, "reason": "removed"})

# Revoke all access from a subject (remove from access list entirely)
def action_access_revoke(a):
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return

    feed = get_feed(a)
    if not feed:
        a.error.label(404, "errors.feed_not_found")
        return

    if not feed_managed(a, feed):
        a.error.label(403, "errors.access_denied")
        return

    subject = a.input("subject")

    if not subject:
        a.error.label(400, "errors.subject_required")
        return
    if len(subject) > 255:
        a.error.label(400, "errors.subject_too_long")
        return

    # Never the owner's own rules: see action_access_set.
    entity = mochi.entity.info(feed["id"])
    if entity and subject == entity.get("creator", ""):
        a.error.label(400, "errors.cannot_remove_owner")
        return

    resource = "feed/" + feed["id"]

    # Revoke all rules for this subject (including wildcard)
    for op in ACCESS_LEVELS + ["*"]:
        mochi.access.revoke(subject, resource, op)

    return {"data": {"success": True}}

# Member management actions

# List members (subscribers) of a feed
def action_member_list(a):
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return

    feed = get_feed(a)
    if not feed:
        a.error.label(404, "errors.feed_not_found")
        return

    if not check_access(a, feed["id"], "manage"):
        a.error.label(403, "errors.access_denied")
        return

    members = mochi.db.rows("select id, name from subscribers where feed=?", feed["id"])
    return {"data": {"members": members}}

def action_member_search(a):
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return
    feed = get_feed(a)
    if not feed:
        a.error.label(404, "errors.feed_not_found")
        return

    # @mention autocomplete, so gate on `comment` (the permission that writes a mention),
    # not manage. Logged-in alone is not enough - a private feed's subscriber
    # names would leak a fragment at a time; check_access admits subscribers.
    if not check_access(a, feed["id"], "comment"):
        a.error.label(403, "errors.access_denied")
        return

    query = (a.input("q") or "").lower().strip()
    if query:
        escaped = query.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
        members = mochi.db.rows(
            "select id, name from subscribers where feed=? and lower(name) like ? escape '\\'",
            feed["id"], "%" + escaped + "%")
    else:
        members = mochi.db.rows("select id, name from subscribers where feed=?", feed["id"])
    return {"data": {"members": members[:20]}}

# Remove a member. There is deliberately no owner-side add: subscription is
# subscriber-initiated, and a roster entry with no matching row on the member's
# server is unsubscribed by the stale-roster guard on the first broadcast.
def action_member_remove(a):
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return

    feed = get_feed(a)
    if not feed:
        a.error.label(404, "errors.feed_not_found")
        return

    if not check_access(a, feed["id"], "manage"):
        a.error.label(403, "errors.access_denied")
        return

    member_id = a.input("member")
    if not member_id or not mochi.text.valid(member_id, "entity"):
        a.error.label(400, "errors.invalid_member_id")
        return

    # Can't remove the owner
    owner_id = None
    entity = mochi.entity.info(feed["id"])
    if entity:
        owner_id = entity.get("creator")
    if member_id == owner_id:
        a.error.label(400, "errors.cannot_remove_owner")
        return

    # Check if actually a member
    if not mochi.db.exists("select 1 from subscribers where feed=? and id=?", feed["id"], member_id):
        a.error.label(404, "errors.not_a_member")
        return

    # Removing a member ends the subscription: the roster row, the reactions
    # and the replay record. The rules naming them stay as the access actions
    # wrote them - revoking them deleted the denies of a capped member's level,
    # who then came back above it through the + grant.
    subscriber_drop(feed["id"], member_id)

    return {"data": {"success": True}}

# Proxy a subscriber's person asset for the roster. Manage-gated like the
# roster, and bound to the subscriber table so it proxies nobody else.
def action_member_asset(a):
    asset = a.input("asset")
    if asset not in ("avatar", "banner", "favicon", "style", "information"):
        a.error.label(404, "errors.unknown_asset")
        return
    if not a.user:
        a.error.label(401, "errors.not_logged_in")
        return
    feed = get_feed(a)
    if not feed:
        a.error.label(404, "errors.feed_not_found")
        return
    if not check_access(a, feed["id"], "manage"):
        a.error.label(403, "errors.access_denied")
        return
    user = a.input("user")
    if not mochi.text.valid(user, "entity") or not mochi.db.exists("select 1 from subscribers where feed=? and id=?", feed["id"], user):
        a.error.label(404, "errors.not_a_member")
        return
    return asset_serve(a, user, "people", asset)

# EVENTS

# unsubscribe_stale asks the owner to drop us when a broadcast arrives for a
# feed we no longer hold. action_subscribe writes the local row before notifying
# the owner, so a missing row is always a stale roster entry, never an in-flight
# subscribe.
def unsubscribe_stale(e):
	feed_id = e.header("from")
	if feed_id:
		mochi.message.send(headers(e.user.identity.id, feed_id, "unsubscribe"))

def event_comment_create(e): # feeds_comment_create_event
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		mochi.log.info("Feeds dropping comment for unknown feed %s (stale subscription); unsubscribing", e.header("from"))
		unsubscribe_stale(e)
		return
	feed_id = feed_data["id"]
		
	comment = {"id": e.content("id"), "post": e.content("post"), "parent": e.content("parent"), "created": e.content("created"), "subscriber": e.content("subscriber"), "name": e.content("name"), "body": e.content("body")}
	# A comment from another network comes as sanitised HTML with its author's
	# page and its id there (phase 16); one of ours carries none of these.
	format = e.content("format") or "text"
	if format not in ("text", "markdown", "html"):
		format = "text"
	page = safe_link(str(e.content("page") or ""))
	remote = str(e.content("remote") or "")
	if len(remote) > 2000:
		remote = ""

	# The name, body and time, checked as schema_import checks them: a comment
	# dated more than a day ahead or a year back is refused.
	checked = comment_checked(comment, mochi.time.now() - 31536000)
	if checked == None:
		mochi.log.info("Feed dropping comment with invalid name, body or timestamp")
		return
	comment.update(checked)

	# One path segment - see segment_valid.
	if not segment_valid(comment["id"]):
		mochi.log.info("Feed dropping comment with invalid ID '%s'", comment["id"])
		return

	# A post's id too, in any feed: the comment's attachments and reactions
	# key on the bare id, which would then be shared.
	if identifier_held(comment["id"]):
		mochi.log.info("Feed dropping comment with duplicate ID '%s'", comment["id"])
		return

	# Skip when the post isn't local yet. comments.post FK would otherwise
	# abort the handler and the comment would be lost. request_resync
	# pulls the canonical schema so we converge on the next event.
	if not mochi.db.exists("select id from posts where id=? and feed=?", comment["post"], feed_id):
		request_resync(feed_id)
		return

	# Bind the anchor against the rows we hold: the post's attachments may arrive
	# in a later batch, in which case the comment stores unanchored and sync does
	# not re-anchor it.
	anchor = comment_anchor(comment["post"], feed_id, e.content("attachment"))
	# Never over a row written since the check: only the comment this stores
	# takes the event's attachments and copies.
	if not mochi.db.execute("insert or ignore into comments ( id, feed, post, parent, subscriber, name, body, format, created, attachment, remote, page, mentions ) values ( ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ? )", comment["id"], feed_id, comment["post"], comment["parent"], comment["subscriber"], comment["name"], comment["body"], format, comment["created"], anchor, remote, page, mention_stored(mention_ids(e.content("mentions")))):
		mochi.log.info("Feed dropping comment with duplicate ID '%s'", comment["id"])
		return
	mochi.db.commit.fire("comments", "insert", comment["id"])

	# Store attachment metadata from the event
	attachments = e.content("attachments") or []
	if attachments:
		attachment_store(attachments, e.header("from"), comment["id"], kind="comment")  # attachment-ok: the sender is the feed (feed_by_id on the from header), and the comment is on its post
	replies_store(comment["id"], e.content("copies"))

	set_post_updated(comment["post"], comment["created"])
	set_feed_updated(feed_id, comment["created"])

	# comment/create WebSocket notification is fired by the commit hook above
	# (see mochi.db.commit.fire / on_db_commit at the top of this file).

	# Create notification for this subscriber about new comment (runs on subscriber's server)
	# Skip notifications for historical comments synced during initial subscription.
	# The ids the writer picked as mentioned tell whether a mention notice
	# went to this subscriber already.
	if not e.content("sync"):
		comment["mentions"] = mention_ids(e.content("mentions"))
		notify_comment(feed_id, user_id, comment)

# How many access notices feeds not held here may raise for the user in an
# hour, whichever servers they are on: a server mints feeds, grants in them
# and its peer id at will, so a count kept by any of them could be started
# again by sending under a new one.
ACCESS_GRANTED_LIMIT = 10

# How many access notices for feeds not held here each feed held here may
# relay in an hour (event_access_relayed): counted apart from those feeds
# tell for themselves, so strangers cannot use up a relay's place, and per
# relay, so the owner of one feed held here cannot raise them without end.
ACCESS_RELAYED_LIMIT = 10

# access_granted_limit(relay) -> the hourly ceiling for notices told through
# relay, '' for those feeds tell for themselves.
def access_granted_limit(relay):
	if relay:
		return development("grants/relayed", ACCESS_RELAYED_LIMIT)
	return development("grants/limit", ACCESS_GRANTED_LIMIT)

# access_granted_counted(relay) -> whether another notice may be raised for a
# feed not held here, counting it: at most ACCESS_GRANTED_LIMIT in any hour
# from feeds telling for themselves, and ACCESS_RELAYED_LIMIT through each
# feed held here that relays. The count is kept in the user's own database
# (notices), where it lasts, and the count and its new row are one
# transaction, so notices arriving together cannot both take the last place.
def access_granted_counted(relay=""):
	now = mochi.time.now()
	tx = mochi.db.transaction()
	tx.execute("delete from notices where created<=?", now - 3600)
	held = tx.row("select count(*) as count from notices where relay=?", relay)
	if held and held["count"] >= access_granted_limit(relay):
		tx.commit()
		return False
	tx.execute("insert into notices (created, relay) values (?, ?)", now, relay)
	tx.commit()
	return True

# A feed's owner tells us they gave us access to it. Unsolicited, like a friend
# invitation, since an invitee holds nothing of the feed yet; core
# authenticates "from" to an entity the sender owns, and the level is pinned to
# what access/set grants. The link opens the feed if we hold it, else discovery
# with its share link, which offers to subscribe; feeds not held here raise
# ACCESS_GRANTED_LIMIT such notices an hour at most, from all servers together.
def event_access_granted(e):
	access_granted_tell(e, e.header("from"), "")

# The same grant told through another feed of its owner's that we hold
# (access_relay): the owner is someone we subscribe to, and only their server
# can send from that feed, so it is told past the limit strangers share, which
# one server could otherwise fill to keep every other grant untold for the
# hour, and counted against the relaying feed's own ACCESS_RELAYED_LIMIT, as
# nothing binds the feed it names to that owner. Through a feed we do not
# hold it is nobody's word for the feed it names, and is dropped; the grant's
# own event is told as any is.
def event_access_relayed(e):
	relay = feed_by_id(e.user.identity.id, e.header("from"))
	if not relay:
		return
	access_granted_tell(e, e.content("feed"), relay["id"])

# access_granted_tell(e, feed_id, relay) raises the notice of a grant in a
# feed: one we do not hold counts towards ACCESS_GRANTED_LIMIT, or, told
# through a feed we hold (relay), towards that feed's ACCESS_RELAYED_LIMIT.
# A feed we do not hold, told through another, is named as it answers for
# itself, never by the name the relay gives.
def access_granted_tell(e, feed_id, relay):
	if type(feed_id) != "string" or not mochi.text.valid(feed_id, "entity"):
		return
	level = e.content("level")
	if level not in ACCESS_LEVELS:
		return
	name = e.content("name")
	if type(name) != "string" or not mochi.text.valid(name, "name"):
		return
	feed_data = feed_by_id(e.user.identity.id, feed_id)
	if feed_data:
		name = feed_data["name"]
		url = post_url(feed_id, "")
	else:
		# Counted before anything is asked, whatever the answer: a relayed
		# notice's lookup is a request this server sends, and a relaying
		# owner whose server answers it badly would otherwise have it sent
		# for every notice without end.
		if not access_granted_counted(relay):
			return
		if relay:
			# The feed a relayed notice names is only the relaying owner's
			# word: it is asked on the server the notice came from, and must
			# answer as a feed the user may view, under its own name.
			peer = e.header("peer") if not e.header("local") else ""
			information = mochi.remote.request(feed_id, "feeds", "info", {}, peer)
			if type(information) != "dict" or information.get("id") != feed_id or not mochi.text.valid(information.get("name"), "name"):
				return
			name = information["name"]
		url = "/feeds/find?link=mochi://" + e.header("peer") + "/" + feed_id
	# Each grant its own event: the same level granted again later is news, a
	# retry of one grant is not. A grant from an older server names none.
	grant = e.content("grant")
	item = level + ":" + grant if type(grant) == "string" and mochi.text.valid(grant, "id") else level
	send_notification(feed_id, "access",
		mochi.app.label("notifications.title.access", feed=name),
		mochi.app.label("notifications.body.access." + level), item, url)

def event_mention_notify(e):
	"""Subscriber receives a mention notification from a feed owner."""
	user_id = e.user.identity.id
	# Only accept a mention from a feed this user actually follows. Otherwise any
	# peer could push a notification with attacker-chosen title/body/destination
	# to any identity (spam / phishing).
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		return
	feed_id = feed_data["id"]
	post_id = e.content("post") or ""
	if post_id and not mochi.text.valid(post_id, "id"):
		return
	title = e.content("title") or ""
	excerpt = e.content("excerpt") or ""
	author = e.content("author") or mochi.app.label("author.fallback")
	# Key on the mentioning comment when there is one: keyed on the post, a
	# mention in a comment reads as a repeat of the post's own and is neither
	# counted nor delivered. An owner too old to send it keys on the post.
	comment = e.content("comment") or ""
	if not mochi.text.valid(comment, "id"):
		comment = ""
	# Build the destination locally from the followed feed - never trust a
	# sender-supplied url.
	send_notification(feed_id, "mention", title,
		mochi.app.label("notifications.body.mentioned", name=author, excerpt=excerpt), comment or post_id, post_url(feed_id, post_id))

def event_comment_edit_submit(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		mochi.log.info("Feeds dropping comment edit submission for feed %s not owned here", e.header("to"))
		return
	feed_id = feed_data["id"]

	sender_id = e.header("from")
	comment_id = e.content("comment")
	post_id = e.content("post")
	body = e.content("body")

	# One path segment - see segment_valid.
	if not segment_valid(comment_id):
		mochi.log.info("Feed dropping comment edit submit with invalid comment ID")
		return
	if not mochi.text.valid(body, "text"):
		mochi.log.info("Feed dropping comment edit submit with invalid body")
		return

	# Verify comment exists and sender is author
	comment = mochi.db.row("select * from comments where id=? and feed=?", comment_id, feed_id)
	if not comment:
		mochi.log.info("Feed dropping comment edit submit for unknown comment '%s'", comment_id)
		return
	if comment["subscriber"] != sender_id:
		mochi.log.info("Feed dropping comment edit submit from non-author")
		return
	# Rewriting a comment needs the standing to comment still: a person the
	# owner has since denied or removed keeps their old comments, unchanged.
	if not check_event_access(sender_id, feed_id, "comment"):
		mochi.log.info("Feed dropping comment edit submit from a sender who may no longer comment")
		return

	# The comment's real post, not the sender's claimed e.content("post"), drives
	# the update, the websocket and the fan-out (#316).
	post_id = comment["post"]

	# The people picked in the edited text replace the stored ids; an edit
	# from a client that sends none leaves them.
	mentions = mention_ids(e.content("mentions"))
	now = mochi.time.now()
	mochi.db.execute("update comments set body=?, edited=? where id=?", body, now, comment_id)
	if mentions != None:
		mochi.db.execute("update comments set mentions=? where id=?", mention_stored(mentions), comment_id)
	mochi.db.commit.fire("comments", "update", comment_id)
	set_post_updated(post_id)
	set_feed_updated(feed_id)

	# comment/edit WebSocket notification is fired by the commit hook above
	# (see mochi.db.commit.fire / on_db_commit at the top of this file).

	# To every other subscriber through the broadcast log, as the owner's own
	# edit goes: replayed to one who was away, in order with the feed's other
	# events.
	edit_event = {"comment": comment_id, "post": post_id, "body": body, "edited": now}
	if mentions != None:
		edit_event["mentions"] = mentions
	broadcast_event(feed_id, "comment/edit", edit_event, sender_id)
	# The subscribers the edit newly mentions, as a new comment's are told.
	if body:
		notify_mentions(feed_id, post_id, body, sender_id, comment["name"], comment_id, mentions, mention_past(comment))

# Handle comment delete request from subscriber (owner receiving delete)
def event_comment_delete_submit(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		mochi.log.info("Feeds dropping comment delete submission for feed %s not owned here", e.header("to"))
		return
	feed_id = feed_data["id"]

	sender_id = e.header("from")
	comment_id = e.content("comment")
	post_id = e.content("post")

	# One path segment - see segment_valid.
	if not segment_valid(comment_id):
		mochi.log.info("Feed dropping comment delete submit with invalid comment ID")
		return

	# Verify comment exists and sender is author
	comment = mochi.db.row("select * from comments where id=? and feed=?", comment_id, feed_id)
	if not comment:
		mochi.log.info("Feed dropping comment delete submit for unknown comment '%s'", comment_id)
		return
	if comment["subscriber"] != sender_id:
		mochi.log.info("Feed dropping comment delete submit from non-author")
		return

	# The comment's real post drives the update, the websocket and the fan-out,
	# not the sender's claimed e.content("post") (#316).
	post_id = comment["post"]

	delete_comment_tree(comment_id)
	set_post_updated(post_id)
	set_feed_updated(feed_id)

	# Send WebSocket notification for real-time UI updates
	fingerprint = mochi.entity.fingerprint(feed_data["id"])
	if fingerprint:
		sender_id = e.header("from")
		websocket_write(fingerprint, {"type": "comment/delete", "feed": feed_data["id"], "post": post_id, "comment": comment_id, "sender": sender_id})

	# To every other subscriber through the broadcast log (see
	# event_comment_edit_submit).
	broadcast_event(feed_id, "comment/delete", {"comment": comment_id, "post": post_id}, sender_id)

def event_comment_reaction(e): # feeds_comment_reaction_event
	user_id = e.user.identity.id
	if not mochi.text.valid(e.content("name"), "name"):
		mochi.log.debug("Feed dropping comment reaction with invalid name '%s'", e.content("name"))
		return
	
	comment_id = e.content("comment")
	post_id = e.content("post")
	
	# Try to get comment data from local DB
	comment_data = mochi.db.row("select * from comments where id=?", comment_id)

	# If comment doesn't exist yet (race condition), use post_id from event
	# The comment will be synced shortly via comment/create event
	if not comment_data:
		mochi.log.info("Feed comment reaction arrived before comment sync, using post_id from event")
		# We'll still process the reaction, just without full comment validation
		if not post_id:
			mochi.log.info("Feed dropping comment reaction with no post_id")
			return
		feed_id_from_event = e.header("from")
		feed_data = feed_by_id(user_id, feed_id_from_event)
		if not feed_data:
			mochi.log.info("Feeds dropping comment reaction for unknown feed %s", feed_id_from_event)
			return
		feed_id = feed_data["id"]
		# reactions.post FK would FK-fail if the post isn't local yet.
		if not mochi.db.exists("select id from posts where id=? and feed=?", post_id, feed_id):
			request_resync(feed_id)
			return
	else:
		comment_id = comment_data["id"]
		post_id = comment_data["post"]
		feed_data = feed_by_id(user_id, comment_data["feed"])
		if not feed_data:
			mochi.log.info("Feeds dropping comment reaction for unknown feed %s", comment_data["feed"])
			return
		feed_id = feed_data["id"]

	result = is_reaction_valid(e.content("reaction"))
	if not result["valid"]:
		mochi.log.info("Feed dropping invalid comment reaction")
		return
	reaction = result["reaction"]

	# Verify event comes from the feed owner
	if e.header("from") != feed_id:
		mochi.log.info("Feed dropping comment reaction from non-owner '%s'", e.header("from"))
		return

	# Apply the reaction locally
	subscriber_id = e.content("subscriber")
	
	# Save reaction to database
	if reaction:
		mochi.log.debug("Saving comment reaction: feed=%s post=%s comment=%s subscriber=%s reaction=%s", feed_id, post_id, comment_id, subscriber_id, reaction)
		mochi.db.execute("replace into reactions ( feed, post, comment, subscriber, name, reaction ) values ( ?, ?, ?, ?, ?, ? )",
			feed_id, post_id, comment_id, subscriber_id, e.content("name"), reaction)
	else:
		withhold(feed_data, reaction_key(post_id, comment_id, str(subscriber_id)))
		mochi.log.debug("Deleting comment reaction: feed=%s comment=%s subscriber=%s", feed_id, comment_id, subscriber_id)
		mochi.db.execute("delete from reactions where feed=? and comment=? and subscriber=?",
			feed_id, comment_id, subscriber_id)

	# Send WebSocket notification for real-time UI updates
	fingerprint = mochi.entity.fingerprint(feed_data["id"])
	if fingerprint:
		mochi.log.debug("Sending WebSocket notification for comment reaction: fingerprint=%s", fingerprint)
		websocket_write(fingerprint, {"type": "react/comment", "feed": feed_data["id"], "post": post_id, "comment": comment_id, "sender": subscriber_id})
	else:
		mochi.log.debug("No fingerprint found for WebSocket notification")

	# Create notification for subscriber about reaction (runs on subscriber's server)
	# Skip notifications for historical reactions synced during initial subscription
	if not e.content("sync"):
		notify_reaction(feed_id, user_id, post_id, comment_id, subscriber_id, e.content("name"), reaction)

# Handle post reaction submission from subscriber (owner receiving reaction)
def event_post_react_submit(e): # feeds_post_react_submit_event
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		mochi.log.info("Feeds dropping post reaction submission for feed %s not owned here", e.header("to"))
		return
	feed_id = feed_data["id"]

	sender_id = e.header("from")
	post_id = e.content("post")
	name = e.content("name")
	mochi.log.debug("feeds.event_post_react_submit start feed=%s post=%s sender=%s reaction=%s user=%s", feed_id, post_id, sender_id, e.content("reaction"), user_id)
	
	if not mochi.text.valid(name, "name"):
		mochi.log.info("Feed dropping post reaction submit with invalid name")
		return

	# Verify post exists
	post_data = mochi.db.row("select * from posts where id=? and feed=?", post_id, feed_id)
	if not post_data:
		mochi.log.info("Feed dropping post reaction submit for unknown post '%s'", post_id)
		return

	# Enforce the react access level, matching the stream-path action_post_react.
	if not check_event_access(sender_id, feed_id, "react"):
		mochi.log.debug("Feed dropping post reaction from member without react access")
		return

	# A submit names its reaction, "" or "none" to withdraw one; one that
	# names none is malformed.
	value = e.content("reaction")
	result = is_reaction_valid(value)
	if value == None or not result["valid"]:
		mochi.log.info("Feed dropping invalid post reaction submit")
		return
	reaction = result["reaction"]

	# Withdrawing a reaction the sender does not hold changes nothing: no
	# row, no update and nothing sent on, so a stranger cannot make the post
	# go out to every member again.
	if not reaction and not mochi.db.exists("select 1 from reactions where feed=? and post=? and comment='' and subscriber=?", feed_id, post_id, sender_id):
		return

	# Store the reaction
	post_reaction_set(post_data, sender_id, name, reaction)

	# Send WebSocket notification to owner for real-time UI updates
	mochi.log.debug("feeds.event_post_react_submit websocket type=react/post feed=%s post=%s sender=%s reaction=%s", feed_id, post_id, sender_id, reaction)
	broadcast_websocket(feed_id, {"type": "react/post", "feed": feed_id, "post": post_id, "sender": sender_id})

	# Create notification for feed owner about reaction (runs on owner's server)
	notify_reaction(feed_id, user_id, post_id, "", sender_id, name, reaction)

	# To every other subscriber through the broadcast log (see
	# event_comment_edit_submit).
	broadcast_event(feed_id, "post/react", {"feed": feed_id, "post": post_id, "subscriber": sender_id, "name": name, "reaction": reaction}, sender_id)

# Handle comment reaction submission from subscriber (owner receiving reaction)
def event_comment_react_submit(e): # feeds_comment_react_submit_event
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		mochi.log.info("Feeds dropping comment reaction submission for feed %s not owned here", e.header("to"))
		return
	feed_id = feed_data["id"]

	sender_id = e.header("from")
	comment_id = e.content("comment")
	post_id = e.content("post")
	name = e.content("name")
	
	if not mochi.text.valid(name, "name"):
		mochi.log.info("Feed dropping comment reaction submit with invalid name")
		return

	# Verify comment exists
	comment_data = mochi.db.row("select * from comments where id=? and feed=?", comment_id, feed_id)
	if not comment_data:
		mochi.log.info("Feed dropping comment reaction submit for unknown comment '%s'", comment_id)
		return

	# The comment's real post, not the sender's claimed e.content("post"),
	# drives the websocket, the notification and the fan-out (#316).
	post_id = comment_data["post"]

	# Enforce the react access level, matching the stream-path action_comment_react.
	if not check_event_access(sender_id, feed_id, "react"):
		mochi.log.debug("Feed dropping comment reaction from member without react access")
		return

	# A submit names its reaction, "" or "none" to withdraw one; one that
	# names none is malformed.
	value = e.content("reaction")
	result = is_reaction_valid(value)
	if value == None or not result["valid"]:
		mochi.log.info("Feed dropping invalid comment reaction submit")
		return
	reaction = result["reaction"]

	# Withdrawing a reaction the sender does not hold changes nothing (see
	# event_post_react_submit).
	if not reaction and not mochi.db.exists("select 1 from reactions where feed=? and post=? and comment=? and subscriber=?", feed_id, post_id, comment_id, sender_id):
		return

	# Store the reaction
	comment_reaction_set(comment_data, sender_id, name, reaction)

	# Send WebSocket notification to owner for real-time UI updates
	broadcast_websocket(feed_id, {"type": "react/comment", "feed": feed_id, "post": post_id, "comment": comment_id, "sender": sender_id})

	# Create notification for feed owner about reaction (runs on owner's server)
	notify_reaction(feed_id, user_id, post_id, comment_id, sender_id, name, reaction)

	# To every other subscriber through the broadcast log (see
	# event_comment_edit_submit).
	broadcast_event(feed_id, "comment/react", {"feed": feed_id, "post": post_id, "comment": comment_id, "subscriber": sender_id, "name": name, "reaction": reaction}, sender_id)

def event_post_create(e): # feeds_post_create_event
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		mochi.log.info("Feeds dropping post for unknown feed %s (stale subscription); unsubscribing", e.header("from"))
		unsubscribe_stale(e)
		return


	# The body and the time, checked as schema_import checks them: a post
	# dated more than a day ahead or a year back is refused.
	now = mochi.time.now()
	checked = post_checked({"body": e.content("body"), "created": e.content("created")}, now - 31536000)
	if checked == None:
		mochi.log.info("Feed dropping post with invalid body or timestamp")
		return
	post = {"id": e.content("id"), "created": checked["created"], "body": checked["body"]}

	if type(post["id"]) != "string" or not mochi.text.valid(post["id"], "id"):
		mochi.log.info("Feed dropping post with invalid ID '%s'", post["id"])
		return

	# A post held already is not written again, and a comment's id would share
	# its attachments and reactions with the post.
	if mochi.db.exists("select 1 from posts where id=?", post["id"]):
		mochi.log.info("Feed dropping post with duplicate ID '%s'", post["id"])
		return
	if mochi.db.exists("select 1 from comments where id=?", post["id"]):
		mochi.log.info("Feed dropping post whose ID '%s' a comment holds", post["id"])
		return

	# Handle extended data (checkin, travelling, etc.)
	data = e.content("data")
	data_str = ""
	if data:
		if not validate_post_data(data):
			mochi.log.info("Feed dropping post with invalid data")
			return
		data = sanitize_post_data(data)
		data_str = json.encode(data)

	# The post's features (phase 17), and for a post from another network its
	# author's id and its id there.
	features = post_features_event(e)
	if features == None:
		mochi.log.info("Feed dropping post with invalid features")
		return
	author = e.content("author")
	if author != None:
		if type(author) != "string" or (author and not mochi.text.valid(author, "author")):
			mochi.log.info("Feed dropping post with invalid author")
			return
		features["author"] = author
	remote = e.content("remote")
	if remote != None:
		if type(remote) != "string" or len(remote) > 2048:
			mochi.log.info("Feed dropping post with invalid remote id")
			return
		features["remote"] = remote

	mmdd = compute_mmdd(post["created"])
	credibility = clamped_score(e.content("credibility"))
	# A post written as plain text, from a Mastodon app, says so; one that
	# says nothing is markdown, as the web client writes.
	format = "text" if e.content("format") == "text" else "markdown"
	if not mochi.db.execute("insert or ignore into posts ( id, feed, body, data, format, created, updated, mmdd, credibility, mentions ) values ( ?, ?, ?, ?, ?, ?, ?, ?, ?, ? )", post["id"], feed_data["id"], post["body"], data_str, format, post["created"], post["created"], mmdd, credibility, mention_stored(mention_ids(e.content("mentions")))):
		mochi.log.info("Feed dropping post with duplicate ID '%s'", post["id"])
		return
	if features:
		clause, values = features_sql(features)
		mochi.db.execute("update posts set " + clause + " where id=?", *(values + [post["id"]]))
	mochi.db.commit.fire("posts", "insert", post["id"])

	# Store attachment metadata from the event
	attachments = e.content("attachments") or []
	if attachments:
		attachment_store(attachments, e.header("from"), post["id"])  # attachment-ok: the sender is the feed (feed_by_id on the from header), and the post is new
	copies_store(post["id"], e.content("copies"))

	# Insert any tags included inline with the post event; an item that is not
	# a tag is skipped, not the post.
	tags = e.content("tags")
	for t in (tags if listlike(tags) else []):
		if type(t) != "dict":
			continue
		mochi.db.execute("insert or ignore into tags (id, object, label, qid, relevance, source) values (?, ?, ?, ?, ?, ?)",
			str(t.get("id", "")), post["id"], str(t.get("label", "")), str(t.get("qid", "")), clamped_relevance(t.get("relevance")), str(t.get("source", "manual")))

	# Pre-compute interest score for subscriber
	score_posts_for_viewer([post["id"]], user_id)

	set_feed_updated(feed_data["id"])

	# Copy post into any aggregating feeds that use this as a source
	# (source_copy leaves a followers-only post out).
	original = mochi.db.row("select * from posts where id=? and feed=?", post["id"], feed_data["id"])
	for source in mochi.db.rows("select id, feed, transform from sources where type='feed/posts' and url=?", e.header("from")) or []:
		copy = source_copy(source, original)
		if not copy:
			continue
		mochi.db.commit.fire("posts", "insert", copy["id"])
		set_feed_updated(source["feed"])
		publish_sourced(source["feed"], copy["id"], copy["body"], copy["format"], {"remote": post["id"], "name": feed_data.get("name", ""), "link": "", "network": "mochi", "created": post["created"], "transformed": copy["transformed"]})
		# Schedule AI tagging for aggregating feed copy
		mochi.schedule.after("schedule_ai_tag", {"feed": source["feed"], "post": copy["id"]}, 0)

	# post/create WebSocket notification is fired by the commit hook above
	# (see mochi.db.commit.fire / on_db_commit at the top of this file).

	# Create notification for this subscriber about new post (runs on subscriber's server)
	# Skip notifications for historical posts synced during initial subscription,
	# for posts older than the feed's read timestamp (already "caught up"), and
	# when the user has turned new-post notifications off for the feed
	if not e.content("sync") and notification_settings(feed_data["id"])["post"]:
		feed_read = feed_data.get("read", 0)
		if number(post["created"]) > feed_read:
			feed_name = feed_data.get("name", mochi.app.label("feed.name.fallback"))
			fingerprint = mochi.entity.fingerprint(feed_data["id"])
			send_notification(feed_data["id"], "post",
				feed_name,
				mochi.app.label("notifications.body.new_posts", count=1),
				post["id"],
				"/feeds/" + (fingerprint or "")
			)


# Handle a manager's edit of a post, asked of the feed's owner (stream-based
# request/response): checked and applied here as an edit made on this server
# is, sent to every subscriber the manager among them, and answered with the
# result or the refusal's label and status.
def event_post_edit_submit(e):
	user_id = e.user.identity.id if e.user and e.user.identity else None
	# Core hands a submit only to the owner of "to", so the feed found
	# here is one this user owns.
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		e.stream.write({"error": "errors.feed_not_found", "code": 404})
		return

	post_id = e.content("post")
	body = e.content("body")
	if not mochi.text.valid(post_id, "id"):
		e.stream.write({"error": "errors.post_not_found", "code": 404})
		return
	if not mochi.text.valid(body, "text"):
		e.stream.write({"error": "errors.invalid_body", "code": 400})
		return

	# Validated and sanitized as the form's data is, since this is the copy
	# that goes out to every subscriber.
	data = e.content("data")
	if data:
		if not validate_post_data(data):
			e.stream.write({"error": "errors.invalid_data", "code": 400})
			return
		data = sanitize_post_data(data)
	features = post_features_event(e)
	if features == None:
		e.stream.write({"error": "errors.invalid_data", "code": 400})
		return
	# A pin is the owner's, made by its own action, not by an edit.
	features = {key: features[key] for key in features if key != "pinned"}

	# What the edit does to the attachments the post holds, bounded as the
	# form's own: the order to keep them in, absent to leave them, and their
	# captions by id. Files are never added this way (post_edit).
	order = e.content("order")
	if order != None:
		if not listlike(order) or len(order) > attachment_object_maximum or any([type(item) != "string" for item in order]):
			e.stream.write({"error": "errors.invalid_data", "code": 400})
			return
		order = list(order)
	captions = e.content("captions") or {}
	if type(captions) != "dict" or len(captions) > 100 or any([type(key) != "string" or type(value) != "string" or len(value) > 1000 for key, value in captions.items()]):
		e.stream.write({"error": "errors.invalid_data", "code": 400})
		return

	def change(post_id, info):
		if order != None:
			attachments_keep(post_id, info["id"], order, [])
		post_captions(post_id, info["id"], captions)
		return None

	# Text written in an app of another network says so; anything else keeps
	# the post's own format.
	format = "text" if e.content("format") == "text" else None

	unsent = []
	result, failure = post_revise(feed_data, post_id, e.header("from"), body, data, features, change, unsent, "", format, mention_ids(e.content("mentions")))
	if failure:
		e.stream.write({"error": failure[1], "code": failure[0]})
		return
	e.stream.write({"success": True, "unsent": unsent})

# Handle post edit event from feed owner (subscriber receiving edit)
def event_post_edit(e):
	user_id = e.user.identity.id
	# An edit asked of a feed this server owns, by a server that predates
	# post/edit/submit, is the owner's to check and answer; it never reads as
	# a stale subscription to drop.
	asked = feed_by_id(user_id, e.header("to"))
	if asked and owned(asked["id"]):
		event_post_edit_submit(e)
		return
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		mochi.log.info("Feeds dropping post edit for unknown feed %s (stale subscription); unsubscribing", e.header("from"))
		unsubscribe_stale(e)
		return

	post_id = e.content("post")
	body = e.content("body")
	edited = e.content("edited")
	data = e.content("data")

	if not mochi.text.valid(post_id, "id"):
		mochi.log.info("Feed dropping post edit with invalid post ID")
		return
	if not mochi.text.valid(body, "text"):
		mochi.log.info("Feed dropping post edit with invalid body")
		return

	post = mochi.db.row("select * from posts where id=? and feed=?", post_id, feed_data["id"])
	if not post:
		mochi.log.info("Feed dropping post edit for unknown post '%s'", post_id)
		request_resync(feed_data["id"])
		return

	# The same treatment the create path gives it: validate and sanitize the
	# dict as it arrives and encode once, so rss.link cannot carry a javascript:
	# URL into every subscriber. Encoding first would hand validate_post_data a
	# string, which has no .get.
	data_value = ""
	if data:
		if not validate_post_data(data):
			mochi.log.info("Feed dropping post edit with invalid post data")
			return
		data_value = json.encode(sanitize_post_data(data))
	features = post_features_event(e)
	if features == None:
		mochi.log.info("Feed dropping post edit with invalid features")
		return

	mochi.db.execute("update posts set body=?, data=?, updated=?, edited=? where id=?", body, data_value, edited, edited, post_id)
	# The body's format, where the owner names it: an edit written in an app
	# of another network turns a post to plain text.
	format = e.content("format")
	if format in ("markdown", "text"):
		mochi.db.execute("update posts set format=? where id=?", format, post_id)
	# The ids the edit picked, where its writer's client sent some.
	mentions = mention_ids(e.content("mentions"))
	if mentions != None:
		mochi.db.execute("update posts set mentions=? where id=?", mention_stored(mentions), post_id)
	if features:
		clause, values = features_sql(features)
		mochi.db.execute("update posts set " + clause + " where id=?", *(values + [post_id]))
	mochi.db.commit.fire("posts", "update", post_id)
	if e.content("copies") != None:
		copies_store(post_id, e.content("copies"))

	# Update attachments from event
	attachments = e.content("attachments")
	if attachments != None:
		attachment_clear(post_id)  # attachment-ok: the sender is the feed, and the post is the feed's (checked above)
		if attachments:
			attachment_store(attachments, e.header("from"), post_id)  # attachment-ok: as above
		# Anchors that pointed at an attachment the edit removed become
		# plain comments here too, matching the owner.
		kept = [att["id"] for att in attachment_list(post_id, feed_data["id"])]
		for c in mochi.db.rows("select id, attachment from comments where post=? and attachment!=''", post_id):
			if c["attachment"] not in kept:
				mochi.db.execute("update comments set attachment='' where id=?", c["id"])

	set_feed_updated(feed_data["id"])

	# post/edit WebSocket notification is fired by the commit hook above
	# (see mochi.db.commit.fire / on_db_commit at the top of this file).

# Handle post novelty update from feed owner (subscriber receiving novelty score).
# Kept for backward compatibility with senders that still emit one
# event per post; new code on the sender side emits post/novelty/batch.
def event_post_novelty(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		return
	post_id = e.content("post")
	novelty = e.content("novelty")
	if type(post_id) != "string" or not post_id or type(novelty) != "int":
		return
	mochi.db.execute("update posts set novelty=? where id=? and feed=?", clamped_score(novelty), post_id, feed_data["id"])

# Batched novelty update. One broadcast carries every novelty change
# made in a single dedup pass on the owner. Cuts per-pass queue cost
# by an order of magnitude on busy news feeds (task #98).
def event_post_novelty_batch(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		return
	items = e.content("items")
	if not listlike(items):
		return
	for item in items:
		# An item that is not one is skipped, not the batch.
		if type(item) != "dict":
			continue
		post_id = item.get("post")
		novelty = item.get("novelty")
		if type(post_id) != "string" or not post_id or type(novelty) != "int":
			continue
		mochi.db.execute("update posts set novelty=? where id=? and feed=?", clamped_score(novelty), post_id, feed_data["id"])

# Handle post credibility update from feed owner (subscriber receiving bulk credibility change)
def event_post_credibility(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		return
	post_ids = e.content("posts")
	credibility = e.content("credibility")
	if not listlike(post_ids) or not post_ids or type(credibility) != "int":
		return
	credibility = clamped_score(credibility)
	post_ids = [p for p in post_ids if type(p) == "string"]
	if len(post_ids) > POSTS_MAXIMUM:
		mochi.log.info("Feeds truncating oversized post/credibility list of %d", len(post_ids))
		post_ids = post_ids[:POSTS_MAXIMUM]
	for batch in chunks(post_ids, BATCH):
		placeholders = ", ".join(["?" for _ in batch])
		args = [credibility] + batch + [feed_data["id"]]
		mochi.db.execute("update posts set credibility=? where id in (" + placeholders + ") and feed=?", *args)
	# Recompute the affected posts so the subscriber's interests sort reflects
	# the new credibility immediately (mirrors event_tag_add). Deleting the rows
	# would drop them to score 0 until an unrelated interest change rescored.
	score_posts_for_viewer(list(post_ids), user_id)

# Handle post delete event from feed owner (subscriber receiving delete)
# Handle a manager's delete of a post, asked of the feed's owner
# (stream-based request/response): checked and deleted here as a delete made
# on this server is, sent to every subscriber the manager among them, and
# answered with the result or the refusal's label and status.
def event_post_delete_submit(e):
	user_id = e.user.identity.id if e.user and e.user.identity else None
	# Core hands a submit only to the owner of "to", so the feed found
	# here is one this user owns.
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		e.stream.write({"error": "errors.feed_not_found", "code": 404})
		return
	post_id = e.content("post")
	if not mochi.text.valid(post_id, "id"):
		e.stream.write({"error": "errors.post_not_found", "code": 404})
		return
	result, failure = post_remove(feed_data, post_id, e.header("from"), "")
	if failure:
		e.stream.write({"error": failure[1], "code": failure[0]})
		return
	e.stream.write({"success": True})

def event_post_delete(e):
	user_id = e.user.identity.id
	# A delete asked of a feed this server owns, by a server that predates
	# post/delete/submit, is the owner's to check and answer; it never reads
	# as a stale subscription to drop.
	asked = feed_by_id(user_id, e.header("to"))
	if asked and owned(asked["id"]):
		event_post_delete_submit(e)
		return
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		mochi.log.info("Feeds dropping post delete for unknown feed %s (stale subscription); unsubscribing", e.header("from"))
		unsubscribe_stale(e)
		return

	post_id = e.content("post")
	if not mochi.text.valid(post_id, "id"):
		mochi.log.info("Feed dropping post delete with invalid post ID")
		return

	withhold(feed_data, post_id)
	post = mochi.db.row("select * from posts where id=? and feed=?", post_id, feed_data["id"])
	if not post:
		mochi.log.info("Feed dropping post delete for unknown post '%s'", post_id)
		return

	mochi.db.execute("delete from tags where object=?", post_id)
	mochi.db.execute("delete from reactions where post=?", post_id)
	mochi.db.execute("delete from boosts where post=?", post_id)
	# The comments' replies on the network go with the post (decision 25),
	# and so do their attachments.
	for c in mochi.db.rows("select id from comments where post=?", post_id):
		reply_delete(c["id"])
		attachment_clear(c["id"], kind="comment")  # attachment-ok: the sender is the feed, and the post is the feed's
	mochi.db.execute("delete from comments where post=?", post_id)
	mochi.db.execute("delete from post_scores where post=?", post_id)
	attachment_clear(post_id)  # attachment-ok: the sender is the feed, and the post is the feed's
	mochi.db.execute("delete from copies where post=?", post_id)
	mochi.db.execute("delete from posts where id=?", post_id)
	mochi.db.execute("delete from follows where post=?", post_id)
	set_feed_updated(feed_data["id"])

	# Send WebSocket notification for real-time UI updates
	fingerprint = mochi.entity.fingerprint(feed_data["id"])
	if fingerprint:
		sender_id = e.header("from")
		websocket_write(fingerprint, {"type": "post/delete", "feed": feed_data["id"], "post": post_id, "sender": sender_id})

# Handle comment edit event from feed owner (subscriber receiving edit)
def event_comment_edit(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		mochi.log.info("Feeds dropping comment edit for unknown feed %s (stale subscription); unsubscribing", e.header("from"))
		unsubscribe_stale(e)
		return

	comment_id = e.content("comment")
	post_id = e.content("post")
	body = e.content("body")
	edited = e.content("edited")

	if not mochi.text.valid(comment_id, "id"):
		mochi.log.info("Feed dropping comment edit with invalid comment ID")
		return
	if not mochi.text.valid(body, "text"):
		mochi.log.info("Feed dropping comment edit with invalid body")
		return

	comment = mochi.db.row("select * from comments where id=? and feed=?", comment_id, feed_data["id"])
	if not comment:
		mochi.log.info("Feed dropping comment edit for unknown comment '%s'", comment_id)
		request_resync(feed_data["id"])
		return

	mochi.db.execute("update comments set body=?, edited=? where id=?", body, edited, comment_id)
	# The ids the edit picked, where its writer's client sent some.
	mentions = mention_ids(e.content("mentions"))
	if mentions != None:
		mochi.db.execute("update comments set mentions=? where id=?", mention_stored(mentions), comment_id)
	mochi.db.commit.fire("comments", "update", comment_id)
	set_post_updated(post_id)
	set_feed_updated(feed_data["id"])

	# comment/edit WebSocket notification is fired by the commit hook above
	# (see mochi.db.commit.fire / on_db_commit at the top of this file).

# The copies of a post the feed's owner made on other networks once the post
# had gone out (schedule_post_publish), for a subscriber to show as the
# owner's own do (decision 31).
def event_post_copies(e):
	feed_data = feed_by_id(e.user.identity.id, e.header("from"))
	if not feed_data:
		return
	post_id = e.content("post")
	if type(post_id) != "string" or not mochi.db.exists("select 1 from posts where id=? and feed=?", post_id, feed_data["id"]):
		return
	copies_store(post_id, e.content("copies"))
	mochi.db.commit.fire("posts", "update", post_id)

# A copy of a comment its Note has confirmed, told by the feed's owner
# (reply_vouch), who holds claimed copies back until then. A comment of the
# user's own keeps the copies its accounts made, which the owner does not
# speak for.
def event_comment_copies(e):
	feed_data = feed_by_id(e.user.identity.id, e.header("from"))
	if not feed_data:
		return
	comment_id = e.content("comment")
	if not mochi.text.valid(comment_id, "id"):
		return
	comment = mochi.db.row("select subscriber from comments where id=? and feed=?", comment_id, feed_data["id"])
	if not comment or comment["subscriber"] == e.user.identity.id:
		return
	replies_store(comment_id, e.content("copies"))

# A comment the feed's owner moved under another comment on the same post: an
# answer to a comment from another network that turned out to be a copy of
# one of ours, which the owner folds into ours (reply_fold), removing the copy
# after its answers have moved, so they are not removed with it.
def event_comment_move(e):
	feed_data = feed_by_id(e.user.identity.id, e.header("from"))
	if not feed_data:
		return
	comment_id = e.content("comment")
	parent_id = e.content("parent")
	if not mochi.text.valid(comment_id, "id") or not mochi.text.valid(parent_id, "id") or comment_id == parent_id:
		return
	comment = mochi.db.row("select post from comments where id=? and feed=?", comment_id, feed_data["id"])
	parent = mochi.db.row("select post from comments where id=? and feed=?", parent_id, feed_data["id"])
	if not comment or not parent or comment["post"] != parent["post"] or comment_under(parent_id, comment_id):
		return
	mochi.db.execute("update comments set parent=? where id=?", parent_id, comment_id)
	mochi.db.commit.fire("comments", "update", comment_id)
	set_post_updated(comment["post"])
	set_feed_updated(feed_data["id"])

# How deep a thread comment_under follows.
COMMENT_DEPTH = 1000

# comment_under(comment_id, ancestor) -> whether a comment is the ancestor or
# answers it, however deeply; True too for a thread past COMMENT_DEPTH or one
# that loops, which nothing may be moved within.
def comment_under(comment_id, ancestor):
	for _ in range(COMMENT_DEPTH):
		if not comment_id:
			return False
		if comment_id == ancestor:
			return True
		row = mochi.db.row("select parent from comments where id=?", comment_id)
		comment_id = row["parent"] if row else ""
	return True

# Handle comment delete event from feed owner (subscriber receiving delete)
def event_comment_delete(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		mochi.log.info("Feeds dropping comment delete for unknown feed %s (stale subscription); unsubscribing", e.header("from"))
		unsubscribe_stale(e)
		return

	comment_id = e.content("comment")
	post_id = e.content("post")

	if not mochi.text.valid(comment_id, "id"):
		mochi.log.info("Feed dropping comment delete with invalid comment ID")
		return

	withhold(feed_data, comment_id)
	comment = mochi.db.row("select * from comments where id=? and feed=?", comment_id, feed_data["id"])
	if not comment:
		mochi.log.info("Feed dropping comment delete for unknown comment '%s'", comment_id)
		return

	delete_comment_tree(comment_id)
	set_post_updated(post_id)
	set_feed_updated(feed_data["id"])

	# Send WebSocket notification for real-time UI updates
	fingerprint = mochi.entity.fingerprint(feed_data["id"])
	if fingerprint:
		sender_id = e.header("from")
		websocket_write(fingerprint, {"type": "comment/delete", "feed": feed_data["id"], "post": post_id, "comment": comment_id, "sender": sender_id})

def event_post_reaction(e): # feeds_post_reaction_event
	user_id = e.user.identity.id
	mochi.log.debug("feeds.event_post_reaction start feed=%s post=%s sender=%s reaction=%s user=%s", e.header("from"), e.content("post"), e.content("subscriber"), e.content("reaction"), user_id)
	if not mochi.text.valid(e.content("name"), "name"):
		mochi.log.debug("Feed dropping post reaction with invalid name '%s'", e.content("name"))
		return
	
	post_data = mochi.db.row("select * from posts where id=?", e.content("post"))
	if not post_data:
		mochi.log.info("Feed dropping post reaction for unknown post")
		# Out-of-order: the post hasn't been delivered yet. Resync via the
		# feed header so we converge.
		feed_id_from_event = e.header("from")
		if feed_id_from_event:
			request_resync(feed_id_from_event)
		return
	post_id = post_data["id"]

	feed_data = feed_by_id(user_id, post_data["feed"])
	if not feed_data:
		mochi.log.info("Feeds dropping post reaction for unknown feed %s", post_data["feed"])
		return
	feed_id = feed_data["id"]

	result = is_reaction_valid(e.content("reaction"))
	if not result["valid"]:
		mochi.log.info("Feed dropping invalid post reaction")
		return
	reaction = result["reaction"]

	# Verify event comes from the feed owner
	if e.header("from") != feed_id:
		mochi.log.info("Feed dropping post reaction from non-owner '%s'", e.header("from"))
		return

	# Apply the reaction locally
	subscriber_id = e.content("subscriber")
	if not reaction:
		withhold(feed_data, reaction_key(post_id, "", str(subscriber_id)))
	post_reaction_set(post_data, subscriber_id, e.content("name"), reaction)

	# Send WebSocket notification for real-time UI updates
	fingerprint = mochi.entity.fingerprint(feed_data["id"])
	if fingerprint:
		mochi.log.debug("feeds.event_post_reaction websocket type=react/post feed=%s post=%s sender=%s reaction=%s", feed_data["id"], post_id, subscriber_id, reaction)
		websocket_write(fingerprint, {"type": "react/post", "feed": feed_data["id"], "post": post_id, "sender": subscriber_id})

	# Create notification for subscriber about reaction (runs on subscriber's server)
	# Skip notifications for historical reactions synced during initial subscription
	if not e.content("sync"):
		notify_reaction(feed_id, user_id, post_id, "", subscriber_id, e.content("name"), reaction)

# Handle feed info request from remote server (stream-based)
def event_info(e):
	user_id = e.user.identity.id if e.user and e.user.identity else None
	feed_id = e.header("to")

	entity = mochi.entity.info(feed_id)
	if not entity or entity.get("class") != "feed":
		e.stream.write({"error": "errors.feed_not_found"})
		return

	# A private feed's name/fingerprint is only disclosed to a caller with
	# view access - knowing the id (e.g. from a share link) must not reveal it.
	if not check_event_access(e.header("from"), feed_id, "view"):
		e.stream.write({"error": "errors.access_denied"})
		return

	e.stream.write({
		"id": entity["id"],
		"name": entity["name"],
		"fingerprint": entity.get("fingerprint", mochi.entity.fingerprint(feed_id)),
		"privacy": entity.get("privacy", "public"),
	})

# Return full feed content for reliable subscription sync
def event_schema(e):
	feed_id = e.header("to")
	entity = mochi.entity.info(feed_id)
	if not entity or entity.get("class") != "feed":
		e.stream.write({"error": "errors.feed_not_found"})
		return

	# A private feed's full content (posts/comments/reactions) is only served
	# to a caller who holds view access. Any peer can invoke this event
	# directly with the feed id, so gating registration (event_subscribe) is
	# not enough - the content dump itself must check the caller (#209).
	if not check_event_access(e.header("from"), feed_id, "view") or development("fail/schema", False):
		e.stream.write({"error": "errors.access_denied"})
		return

	# A request carrying `part` (a cursor) asks for one part of the schema
	# (schema_part). The gate above runs for every part, so a peer that loses
	# view access stops at its next part.
	part = None if development("answers/whole", False) else e.content("part")
	if part != None and not part_cursor(part, SCHEMA_SPECS):
		e.stream.write({"error": "errors.invalid_data"})
		return

	# A subscriber asking for the schema, or for its first part, names itself
	# (register), and is registered before it is read: every change after the
	# read then reaches it by broadcast, and none falls between the read and a
	# later registration.
	requester = e.header("from")
	subscribed = False
	register = e.content("register")
	first = part == None or (part["list"] == SCHEMA_START["list"] and not part["after"])
	if first and type(register) == "dict" and type(register.get("name")) == "string" and mochi.text.valid(register["name"], "line"):
		feed_data = feed_by_id(e.user.identity.id, feed_id)
		if feed_data:
			subscriber_register(e.user.identity.id, feed_data, requester, register["name"])
			subscribed = True
	if not subscribed:
		subscribed = mochi.db.exists("select 1 from subscribers where feed=? and id=?", feed_id, requester)
	if part != None:
		schema_part(e, feed_id, part, subscribed)
		return

	# The whole schema, for a requester from before parts. A followers-only
	# post is for subscribers, as the feed's pages keep it.
	hidden = "" if subscribed else " and visibility!='followers'"

	# The schema is everything a post event would carry for the feed's newest
	# posts, so a subscriber that takes it is replayed nothing. Each list is
	# bounded, as a dump of a large feed's whole history could run to tens of
	# thousands of rows, past core's cap of 10,000 elements in one array.
	window = "select id from posts where feed=?" + hidden + " order by created desc limit " + str(schema_posts)
	posts = mochi.db.rows("select id, body, data, format, created, updated, edited, up, down, credibility, author, remote, visibility, warning, sensitive, language, pinned, mentions from posts where feed=?" + hidden + " order by created desc limit ?", feed_id, schema_posts) or []
	# The newest posts' comments first, and a post's oldest first: a reply is
	# newer than the comment it answers, so where the bound cuts into a post's
	# comments it keeps every comment a kept reply answers. Applied oldest first.
	comments = mochi.db.rows("select c.id, c.post, c.parent, c.subscriber, c.name, c.body, c.format, c.created, c.edited, c.attachment, c.remote, c.page, c.mentions from comments c join posts p on p.id=c.post where c.feed=? and c.post in (" + window + ") order by p.created desc, c.created, c.rowid limit ?", feed_id, feed_id, development("schema/comments", schema_comments)) or []
	comments = sorted(comments, key=lambda c: c["created"])
	# The newest posts' reactions first, and only on the comments carried.
	carried = [c["id"] for c in comments]
	marks = ", ".join(["?" for _ in carried])
	scope = "r.comment=''" + (" or r.comment in (" + marks + ")" if carried else "")
	reactions = mochi.db.rows("select r.post, r.comment, r.subscriber, r.name, r.reaction from reactions r join posts p on p.id=r.post where r.feed=? and r.post in (" + window + ") and (" + scope + ") order by p.created desc limit ?", *([feed_id, feed_id] + carried + [development("schema/reactions", schema_reactions)])) or []

	# Tags nest within each post, for the carried posts only
	all_tags = mochi.db.rows("select id, object, label, qid, relevance, source from tags where object in (" + window + ")", feed_id) or []
	tags_by_post = {}
	for t in all_tags:
		pid = t.get("object", "")
		if pid not in tags_by_post:
			tags_by_post[pid] = []
		tags_by_post[pid].append({"id": t["id"], "label": t["label"], "qid": t.get("qid", ""), "relevance": t.get("relevance", 0), "source": t.get("source", "manual")})

	# Attachment metadata for every dumped post, and every dumped comment, in
	# one query each, grouped by object id, rather than a query per row.
	# Metadata only — files still fetch on demand from the owner.
	attachments_by_post = attachment_list_many([p["id"] for p in posts], feed_id)
	attachments_by_comment = attachment_list_many(carried, feed_id, kind="comment")
	copies = copies_by_posts([p["id"] for p in posts])

	for p in posts:
		post_tags = tags_by_post.get(p["id"], [])
		if post_tags:
			p["tags"] = post_tags
		atts = attachments_by_post.get(p["id"], [])
		if atts:
			p["attachments"] = atts
		if copies.get(p["id"]):
			p["copies"] = copies[p["id"]]

	for c in comments:
		atts = attachments_by_comment.get(c["id"], [])
		if atts:
			c["attachments"] = atts

	e.stream.write(development_answer("schema/whole", {
		"posts": posts,
		"comments": comments,
		"reactions": reactions,
	}))

# schema_part(e, feed_id, part, subscribed) answers one bounded part of the
# schema from the cursor part on: the window's posts, then their comments
# oldest first, then their reactions, each row carrying what nests in it. The
# part echoes its cursor, which tells the requester it is held to PART_ROWS.
# A requester that is not a subscriber is sent no followers-only post, nor
# anything on one.
def schema_part(e, feed_id, part, subscribed):
	specs = SCHEMA_SPECS if subscribed else SCHEMA_VISIBLE
	budget = part_budget()
	lists, next = part_take(specs, SCHEMA_ORDER, {"posts": [feed_id, feed_id], "comments": [feed_id, feed_id], "reactions": [feed_id, feed_id]}, part, budget)
	for name in ["posts", "comments"]:
		rows = lists[name]
		lists[name] = part_attach(name, rows, feed_id, budget)
		if len(lists[name]) < len(rows):
			# Trimmed for what nests in them: what follows waits too.
			last = lists[name][-1]
			next = {"list": name, "after": [str(last[k]) for k in specs[name]["keys"]]}
			if name == "posts":
				lists["comments"] = []
			lists["reactions"] = []
			break
	reply = {"part": part}
	reply.update(lists)
	if next:
		reply["next"] = next
	e.stream.write(development_answer("schema/part", reply))

# part_attach(name, rows, feed_id, budget) nests in each row of a part what
# travels inside it - a post's tags, attachments and copies on other networks,
# a comment's attachments - charged to the bytes left, and answers the rows
# that fit: a row whose nested rows overrun them waits for the next part.
# Attachments are metadata only; files still fetch on demand from the owner.
def part_attach(name, rows, feed_id, budget):
	if not rows:
		return rows
	ids = [row["id"] for row in rows]
	attachments = attachment_list_many(ids, feed_id, kind="comment" if name == "comments" else "object")
	tags = {}
	copies = {}
	if name == "posts":
		marks = ",".join(["?" for _ in ids])
		for t in mochi.db.rows("select id, object, label, qid, relevance, source from tags where object in (" + marks + ")", *ids) or []:
			tags.setdefault(t["object"], []).append({"id": t["id"], "label": t["label"], "qid": t.get("qid", ""), "relevance": t.get("relevance", 0), "source": t.get("source", "manual")})
		copies = copies_by_posts(ids)
	kept = []
	for row in rows:
		nested = {"attachments": (attachments.get(row["id"]) or [])[:attachment_object_maximum], "tags": tags.get(row["id"], []), "copies": copies.get(row["id"], [])}
		cost = PART_ATTACHMENT * (len(nested["attachments"]) + len(nested["tags"]) + len(nested["copies"]))
		if kept and cost > budget["bytes"]:
			break
		budget["bytes"] -= cost
		for key in ["attachments", "tags", "copies"]:
			if nested[key]:
				row[key] = nested[key]
		kept.append(row)
	return kept

# True if post_id is held locally under THIS feed. The owner's dump can name a
# post the subscriber lacks - outside the dump window, or dropped - or one that
# collides with another local feed's post; comments, reactions and tags key on
# the post alone and must be grafted onto neither.
def held_post(post_id, feed_id):
	if not post_id:
		return False
	return mochi.db.exists("select 1 from posts where id=? and feed=?", post_id, feed_id)

# True if comment_id is held locally under this feed.
def held_comment(comment_id, feed_id):
	if not comment_id:
		return False
	return mochi.db.exists("select 1 from comments where id=? and feed=?", comment_id, feed_id)

# identifier_held(id) -> whether a post or a comment, in any feed, holds id.
# Peers name the ids of both, and what hangs off a bare id (tags, reactions,
# attachments) must never be shared by two rows.
def identifier_held(id):
	return mochi.db.exists("select 1 from posts where id=? union all select 1 from comments where id=?", id, id)

def schema_arrived(schema):
	"""Whether the owner sent a schema, rather than nothing or a refusal."""
	return type(schema) == "dict" and not schema.get("error")

def schema_list(schema, name):
	"""The rows of one list a schema carries; anything not a row is left out."""
	value = schema.get(name)
	if not listlike(value):
		return []
	return [row for row in value if type(row) == "dict"]

# withhold notes a row the owner removed while this subscriber is still taking
# the feed's schema, so that the schema, read before the removal, does not
# bring it back. Kept until the subscription completes (feed_completed).
def withhold(feed_data, object):
	if feed_data.get("populated") == 0:
		mochi.db.execute("insert or ignore into withheld (feed, object) values (?, ?)", feed_data["id"], object)

def reaction_key(post, comment, subscriber):
	return post + "/" + comment + "/" + subscriber

# schema_fetch(feed_id, peer, part, name) -> one part of the owner's schema,
# asked for as a subscriber of that name when one is given, which the owner
# registers before it reads the part. An owner that predates parts ignores
# `part` and answers the whole schema, which carries no `next` and so is
# complete on its own.
def schema_fetch(feed_id, peer, part, name=None):
	content = {} if development("asks/whole", False) else {"part": part}
	if name:
		content["register"] = {"name": name}
	return mochi.remote.request(feed_id, "feeds", "schema", content, peer)

# insert_feed_schema(feed_id, schema, peer, started, parts, budget) imports
# schema, a part of the owner's schema already received, then pulls and
# imports the parts after it until budget seconds (PART_TIME when not given)
# have passed since started; parts counts the parts the pull took before this
# one. True when the last part arrived: only then may the caller complete the
# subscription (feed_completed). A pull that runs out of time is continued by
# schedule_schema, and one whose part goes unanswered is tried again a few
# times; one that breaks a bound leaves the parts before it in place for the
# next resync, which imports idempotently. A subscribe passes a budget of 0, so
# it answers its client after the first part and a continuation takes the rest.
#
# subscribed says the pull was begun under the subscription (pull_subscribed),
# which its continuations carry: such a pull stops once the subscription is
# gone, even where the feed is kept for a source, and any pull stops once the
# feed is dropped (schema_held), checked before each part is imported and after.
def insert_feed_schema(feed_id, schema, peer=None, started=None, parts=0, budget=None, subscribed=False):
	if started == None:
		started = mochi.time.now()
	if budget == None:
		budget = development("parts/time", PART_TIME)
	for _ in range(PART_PARTS):
		if parts >= PART_PARTS:
			break
		parts += 1
		if not schema_arrived(schema):
			return False
		if schema.get("part") != None and not part_bounded(schema, SCHEMA_ORDER):
			return False
		if not schema_held(feed_id, subscribed):
			return False
		inserted = schema_import(feed_id, schema)
		if parts == 2 and development("races/unsubscribe", False):
			mochi.db.execute("delete from subscribers where feed=?", feed_id)
		# Checked again once the part is imported, so also before every fetch
		# the loop makes: a drop that ran while the part was imported left what
		# the part stored after it on posts and comments the drop removed.
		if not schema_held(feed_id, subscribed):
			schema_stray(inserted)
			return False
		next = schema.get("next")
		if next == None:
			return True
		if not part_cursor(next, SCHEMA_SPECS):
			return False
		if mochi.time.now() - started >= budget:
			schema_resume(feed_id, "stopped", next, parts, 0, subscribed)
			return False
		mochi.db.execute("update feeds set synced=? where id=?", mochi.time.now(), feed_id)
		schema = schema_fetch(feed_id, peer, next)
		if not schema_arrived(schema):
			schema_resume(feed_id, schema_outcome(schema), next, parts, 0, subscribed)
			return False
	return False

# pull_subscribed(feed_id) -> whether a pull of the feed beginning now begins
# under the subscription: this user subscribes to it, rather than holding it
# only for a source.
def pull_subscribed(feed_id):
	return mochi.db.exists("select 1 from subscribers where feed=?", feed_id)

# schema_held(feed_id, subscribed) -> whether a pull of the feed may go on: the
# feed is still held here from another server, and for a pull begun under the
# subscription, the subscription is still held.
def schema_held(feed_id, subscribed):
	if subscribed:
		return mochi.db.exists("select 1 from feeds f join subscribers s on s.feed=f.id where f.id=? and f.server!=''", feed_id)
	return mochi.db.exists("select 1 from feeds where id=? and server!=''", feed_id)

# schema_stray(inserted) removes what a part stored, after a drop beside it,
# on a post or comment the drop removed: tags, copies and attachments carry no
# foreign key, so nothing else stops one outliving its post.
def schema_stray(inserted):
	rows = development("parts/rows", PART_ROWS)
	for start in range(0, len(inserted), rows):
		batch = inserted[start:start + rows]
		marks = ", ".join(["?" for _ in batch])
		mochi.db.execute("delete from tags where object in (" + marks + ") and object not in (select id from posts)", batch)
		mochi.db.execute("delete from copies where account='' and post in (" + marks + ") and post not in (select id from posts)", batch)
		mochi.db.execute("delete from attachments where entity!='' and object in (" + marks + ") and ((kind='object' and object not in (select id from posts)) or (kind='comment' and object not in (select id from comments)))", batch)

# schema_outcome(reply) -> "unanswered" when a part could not be fetched at all,
# "failed" when the owner answered with a refusal.
def schema_outcome(reply):
	return "unanswered" if type(reply) != "dict" or reply.get("transport") else "failed"

# schema_resume(feed_id, outcome, cursor, parts, attempt, subscribed) leaves
# the rest of a pull that stopped short to a continuation: at once when its
# time ran out, and after a pause when a part went unanswered, PART_RETRIES
# times in a row at most. A pull the owner refused waits for the next resync.
def schema_resume(feed_id, outcome, cursor, parts, attempt=0, subscribed=False):
	data = {"feed": feed_id, "cursor": cursor, "parts": parts, "subscribed": subscribed}
	if outcome == "stopped":
		data["attempt"] = 0
		mochi.schedule.after("schedule_schema", data, development("parts/delay", 0))
	elif outcome == "unanswered" and attempt < PART_RETRIES:
		data["attempt"] = attempt + 1
		mochi.schedule.after("schedule_schema", data, 60 * (attempt + 1) * (attempt + 1))

# schedule_schema(e): a continuation of a pull schema_resume left, taking the
# parts from its cursor on, within its own time. The subscription is complete
# once the last part is stored. One whose feed was dropped, or whose
# subscription it was begun under ended, does nothing (schema_held); a drop or
# an unsubscribe also cancels the ones pending (pull_cancel), since the
# subscription may be made again before they come due.
def schedule_schema(e):
	if e.source != "schedule" or development("fail/continue", False):
		return
	feed_id = e.data.get("feed", "")
	cursor = e.data.get("cursor")
	if not mochi.text.valid(feed_id, "entity") or not part_cursor(cursor, SCHEMA_SPECS):
		return
	subscribed = e.data.get("subscribed") == True
	if not schema_held(feed_id, subscribed):
		return
	row = mochi.db.row("select server from feeds where id=?", feed_id)
	if not row or not row["server"]:
		return
	parts = int(number(e.data.get("parts"), 0))
	attempt = int(number(e.data.get("attempt"), 0))
	started = mochi.time.now()
	mochi.db.execute("update feeds set synced=? where id=?", started, feed_id)
	peer = mochi.remote.peer(row["server"])
	schema = schema_fetch(feed_id, peer, cursor)
	if not schema_arrived(schema):
		schema_resume(feed_id, schema_outcome(schema), cursor, parts, attempt, subscribed)
		return
	if insert_feed_schema(feed_id, schema, peer, started, parts, None, subscribed):
		schema_completed(feed_id)

# schema_completed(feed_id): a pull reached the last part, so the subscription
# is whole (feed_completed), its idle timer starts again, and an open page
# reloads it.
def schema_completed(feed_id):
	feed_completed(feed_id)
	mochi.broadcast.touch(feed_id)
	fingerprint = mochi.entity.fingerprint(feed_id)
	if fingerprint:
		websocket_write(fingerprint, {"type": "feed/resynced", "feed": feed_id})

# schema_import(feed_id, schema) stores one part of the owner's schema, or a
# whole schema from an owner that predates parts.
def schema_import(feed_id, schema):
	"""Store what a feed's schema holds that this subscriber does not. What it
	holds already stays as it is: events can reach it while the schema is on
	its way, so the schema can be older than them. It fills gaps, and leaves
	out what the owner removed meanwhile (withheld). Returns the posts and
	comments it inserted."""
	withheld = {}
	for row in mochi.db.rows("select object from withheld where feed=?", feed_id) or []:
		withheld[row["object"]] = True
	inserted = {}
	added = {}
	for p in schema_list(schema, "posts"):
		id = p.get("id", "")
		# A post's id has core's uid shape, as event_post_create holds it to.
		if type(id) != "string" or not mochi.text.valid(id, "id") or withheld.get(id):
			continue
		# The features, author and remote id a post event would carry, each
		# checked as event_post_create checks it. One that fails is left out
		# rather than the post, which the owner holds and shows.
		features = {}
		for key in ("visibility", "warning", "sensitive", "language", "pinned"):
			one = post_features_read(lambda name: p.get(name) if name == key else None)
			if one:
				features.update(one)
		author = p.get("author")
		if type(author) == "string" and (not author or mochi.text.valid(author, "author")):
			features["author"] = author
		remote = p.get("remote")
		if type(remote) == "string" and len(remote) <= 2048:
			features["remote"] = remote
		credibility = clamped_score(p.get("credibility"))
		# The body, times and counts, checked as event_post_create checks
		# them; the schema legitimately carries posts older than a year.
		checked = post_checked(p, 0)
		if checked == None:
			continue
		mmdd = compute_mmdd(checked["created"])
		# A comment's id would share its attachments and reactions with the
		# post.
		if mochi.db.exists("select 1 from comments where id=?", id):
			continue
		# A colliding id names a post held already, here or in another feed:
		# only a post this inserts gets the rest.
		# Written while the feed is held, checked in the insert itself, as each
		# row below is: a drop beside the pull could remove the feed or post a
		# row's foreign key needs between a separate check and the write.
		if not mochi.db.execute(
			"insert or ignore into posts (id, feed, body, data, format, created, updated, edited, up, down, mmdd, credibility, mentions) select ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ? where exists (select 1 from feeds where id=?)",
			id, feed_id, checked["body"], safe_post_data(p.get("data", "")),
			"text" if p.get("format") == "text" else "markdown",
			checked["created"], checked["updated"], checked["edited"],
			checked["up"], checked["down"], mmdd, credibility,
			mention_stored(mention_ids(p.get("mentions"))), feed_id
		):
			continue
		inserted[id] = True
		if features:
			clause, values = features_sql(features)
			mochi.db.execute("update posts set " + clause + " where id=?", *(values + [id]))
		if development("races/drop", False):
			feed_drop(feed_id)
		atts = p.get("attachments") or []
		if atts:
			attachment_store(atts, feed_id, id)  # attachment-ok: a post of the feed's own dump, pulled from the feed and just inserted
		copies_store(id, p.get("copies"))
		tags = p.get("tags")
		for t in (tags if listlike(tags) else []):
			if type(t) == "dict":
				mochi.db.execute(
					"insert or ignore into tags (id, object, label, qid, relevance, source) values (?, ?, ?, ?, ?, ?)",
					t.get("id", ""), id, t.get("label", ""),
					tag_text(t.get("qid")), clamped_relevance(t.get("relevance")), tag_source(t.get("source"))
				)
	# Comments come oldest first, within a part and across a pull's parts, so
	# a reply follows the comment it answers; one answering a comment not held
	# here - withheld, or left out itself - is left out with it.
	for c in schema_list(schema, "comments"):
		id = c.get("id", "")
		if not segment_valid(id) or withheld.get(id):
			continue
		# A post's id, in any feed, would share its attachments and reactions
		# with the comment. A comment of another feed is left alone by the
		# insert below.
		if mochi.db.exists("select 1 from posts where id=?", id):
			continue
		parent = c.get("parent", "")
		if type(parent) != "string" or (parent and not held_comment(parent, feed_id)):
			continue
		# Only onto a post held under this feed: the dump may name one outside
		# its window, or one that collides with another feed's post.
		if not held_post(c.get("post", ""), feed_id):
			continue
		# Checked as event_comment_create checks them; the schema legitimately
		# carries comments older than a year.
		checked = comment_checked(c, 0)
		if checked == None:
			continue
		format = c.get("format") or "text"
		if format not in ("text", "markdown", "html"):
			format = "text"
		remote = str(c.get("remote") or "")
		if len(remote) > 2000:
			remote = ""
		if not mochi.db.execute(
			"insert or ignore into comments (id, feed, post, parent, subscriber, name, body, format, created, edited, attachment, remote, page, mentions) select ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ? where exists (select 1 from posts where id=? and feed=?)",
			id, feed_id, c.get("post", ""), c.get("parent", ""),
			checked["subscriber"], checked["name"], checked["body"], format,
			checked["created"], checked["edited"],
			comment_anchor(c.get("post", ""), feed_id, c.get("attachment", "")),
			remote, safe_link(str(c.get("page") or "")),
			mention_stored(mention_ids(c.get("mentions"))), c.get("post", ""), feed_id
		):
			continue
		added[id] = True
		atts = c.get("attachments") or []
		if atts:
			attachment_store(atts, feed_id, id, kind="comment")  # attachment-ok: a comment of the feed's own dump, pulled from the feed and just inserted
	for r in schema_list(schema, "reactions"):
		# Only onto a post, and a comment when it names one, held under this feed.
		if not held_post(r.get("post", ""), feed_id):
			continue
		if r.get("comment", "") and not held_comment(r.get("comment", ""), feed_id):
			continue
		if withheld.get(reaction_key(str(r.get("post", "")), str(r.get("comment", "")), str(r.get("subscriber", "")))):
			continue
		# One of the reactions the app knows, by a named subscriber, as the
		# reaction events take them.
		reaction = r.get("reaction")
		name = r.get("name")
		subscriber = r.get("subscriber")
		if type(reaction) != "string" or not reaction or not is_reaction_valid(reaction)["valid"]:
			continue
		if type(name) != "string" or not mochi.text.valid(name, "line") or type(subscriber) != "string" or not subscriber:
			continue
		mochi.db.execute(
			"insert or ignore into reactions (feed, post, comment, subscriber, name, reaction) select ?, ?, ?, ?, ?, ? where exists (select 1 from posts where id=? and feed=?)",
			feed_id, r.get("post", ""), r.get("comment", ""),
			subscriber, name, reaction,
			r.get("post", ""), feed_id
		)
	# Tags as an older owner sends them, beside its posts
	for t in schema_list(schema, "tags"):
		if not inserted.get(t.get("object", "")):
			continue
		mochi.db.execute(
			"insert or ignore into tags (id, object, label, qid, relevance, source) values (?, ?, ?, ?, ?, ?)",
			t.get("id", ""), t.get("object", ""), t.get("label", ""),
			tag_text(t.get("qid")), clamped_relevance(t.get("relevance")), tag_source(t.get("source"))
		)
	return list(inserted) + list(added)

# The schema a new subscriber pulls carries a feed's newest schema_posts posts,
# their comments and their reactions. The whole schema, for a requester from
# before parts, carries schema_comments of the comments and schema_reactions of
# the reactions, the newest posts' first: each under core's cap of 10,000
# elements in an array.
schema_posts = 1000
schema_comments = 8000
schema_reactions = 9000

# SCHEMA PARTS
#
# Core decodes at most 10,000 elements in one array and 100 MB on one stream,
# each read within 30 seconds, so the schema of a busy feed cannot travel as
# one reply. A schema request carrying `part` (a cursor) is answered with one
# bounded part: at most PART_ROWS rows and about PART_BYTES bytes, taken in key
# order from the posts, then their comments, then their reactions, with `next`
# naming the cursor of the part after it. The last part carries no `next`. A
# request without `part` gets the whole schema, as owners before parts
# answered every one, and a requester takes a reply without the `part` echo as
# whole.
PART_ROWS = 1000
PART_BYTES = 8388608
# The most parts a pull follows, across its continuations. Core allows an app
# 600 remote calls a minute to one target.
PART_PARTS = 500
# The bytes one row nested in a part's row - an attachment, a tag, a copy on
# another network - is counted as.
PART_ATTACHMENT = 1024
# The seconds a pull runs before it leaves the rest to a continuation, well
# under the time limit of the event it runs in.
PART_TIME = 60

# development(name, default) -> value: what a test sets for name on a
# development server (mochi.development.value), so a flow can page a small
# feed, throttle or delay without rewriting this file: "parts/rows" and
# "parts/time" (PART_ROWS, PART_TIME), "views/rows", "views/time" and
# "views/gathered" (VIEW_*), "grants/limit" (ACCESS_GRANTED_LIMIT),
# "grants/relayed" (ACCESS_RELAYED_LIMIT), "publish/delay" and
# "publish/lease" (PUBLISH_LEASE), "fail/publish", "adopt/delay",
# "images/count", "images/pace" and "images/lease" (IMAGE_COUNT, IMAGE_PACE,
# IMAGE_LEASE), "checks/delay", "checks/wait" and
# "checks/maximum" (CHECK_DELAY, CHECK_WAIT, CHECKS_MAXIMUM), "polls/budget",
# "polls/lock" and "polls/safety" (POLL_*),
# "schema/comments" and "schema/reactions" (schema_comments,
# schema_reactions), "jobs/interval" (ACCOUNT_JOBS_INTERVAL),
# "resync/throttle" (RESYNC_THROTTLE), "fill/waits" (fill_waits, as a JSON
# list), "parts/delay" (the seconds before a continuation) and "ranks/delay"
# (the seconds before an AI ranking asked for runs). default everywhere else,
# and on a core from before it.
#
# A test also sets the points where it makes a peer hostile or broken, or a
# race land the same way every time, each inert unless set: "fail/schema"
# (the owner refuses every part of its schema), "fail/subscribe" (a
# subscribe's own pull of the schema fails), "fail/name" (it asks without
# registering, as any peer with view access may), "fail/message" (a subscribe
# sends no subscribe message), "fail/location" (the directory names no
# location for a feed), "fail/complete" (no pull completes a subscription),
# "fail/continue" (a continuation does nothing), "fail/fill" (the owner's
# answer to a subscribe starts no pull), "fail/wikidata" (qid_search),
# "parts/short" (a part sends one row fewer than it sized, as a row removed
# between its two reads leaves it), "parts/first" (a subscribe's pull takes
# its first part and hands on nothing), "asks/whole" (a subscriber asks for
# the schema whole, as one from before parts), "answers/whole" (the owner
# answers it whole, as one from before parts), "accounts/standin"
# (development_standin), the races/<point> below, and development_answer.
def development(name, default):
	return mochi.development.value(name, default) if hasattr(mochi, "development") else default

# development_answer(name, reply) -> reply, or, where a test sets the
# development value answers/<name>, what a hostile or broken peer would send
# in its place, for a test of the side that reads it. The value is a JSON
# object: "is", the whole answer; "set", fields given these values; "unset",
# fields removed; "add", rows put at the end of the lists so named; "head",
# rows put at their start; "each", fields set on every row of them; "repeat",
# copies of a list's first row with these fields changed, put at its end. A
# name with dots in it ("posts.0.attachments") reaches into the answer, a
# number naming a row of a list. Answered here: "schema/whole" (the whole
# schema event_schema answers a requester from before parts), "schema/part"
# (schema_part), "posts" (event_view) and "items" (view_items).
def development_answer(name, reply):
	text = development("answers/" + name, "")
	if not text:
		return reply
	change = json.decode(text, None)
	if type(change) != "dict":
		return reply
	if "is" in change:
		return change["is"]
	answer = dict(reply) if type(reply) == "dict" else {}
	for path, value in (change.get("set") or {}).items():
		development_place(answer, path, value)
	for path in change.get("unset") or []:
		development_place(answer, path, None, True)
	for path, rows in (change.get("add") or {}).items():
		development_place(answer, path, list(development_found(answer, path) or []) + rows)
	for path, rows in (change.get("head") or {}).items():
		development_place(answer, path, rows + list(development_found(answer, path) or []))
	for path, fields in (change.get("each") or {}).items():
		development_place(answer, path, [development_merged(row, fields) for row in development_found(answer, path) or []])
	for path, copies in (change.get("repeat") or {}).items():
		rows = list(development_found(answer, path) or [])
		if rows:
			development_place(answer, path, rows + [development_merged(rows[0], fields) for fields in copies])
	return answer

# development_step(node, name) -> what name is in node: a dictionary's field,
# or the row a number names in a list; None where there is none.
def development_step(node, name):
	if type(node) == "dict":
		return node.get(name)
	if type(node) in ("list", "tuple") and name.isdigit() and int(name) < len(node):
		return node[int(name)]
	return None

# development_found(answer, path) -> what the dotted path names in answer.
def development_found(answer, path):
	node = answer
	for name in path.split("."):
		node = development_step(node, name)
	return node

# development_place(answer, path, value, remove) gives the dotted path in
# answer the value, or removes it, copying each dictionary and list on the way
# so the reply it was copied from is left as it was. A path through a row a
# list does not hold changes nothing.
def development_place(answer, path, value, remove=False):
	names = path.split(".")
	node = answer
	for name in names[:-1]:
		child = development_step(node, name)
		if type(child) == "dict":
			child = dict(child)
		elif type(child) in ("list", "tuple"):
			child = list(child)
		elif type(node) == "dict":
			child = {}
		else:
			return
		if type(node) == "dict":
			node[name] = child
		else:
			node[int(name)] = child
		node = child
	if type(node) != "dict":
		return
	if remove:
		node.pop(names[-1], None)
	else:
		node[names[-1]] = value

# development_merged(row, fields) -> a copy of row with fields set, or row as
# it is where it is no dictionary.
def development_merged(row, fields):
	if type(row) != "dict":
		return row
	merged = dict(row)
	merged.update(fields)
	return merged

# The races a test has land at one place, each the development value
# races/<point>, read as the account the call runs as, so a test sets it for
# its own users alone: "drop" (a feed is dropped while a part is imported,
# after a post's insert and before its attachments are stored:
# schema_import), "unsubscribe" (the subscription ends once a pull has
# imported its second part, the feed kept: insert_feed_schema), "import" (a
# part lands after a drop cleared the feed's attachments and before its
# transaction, and another after it: feed_drop), "resync" (a resync starts
# while a subscribe's pull is on its way: action_subscribe), "note" (a
# comment's event confirms the Note it carries as "race" just after the
# comment's claims are read: event_comment_add), "taken", a label's
# start (a subscriber's tag of such a label is taken back while the owner
# looks it up: tag_drain), and "categories" (a run of schedule_rss_tags dies
# once a post's tags are made and before the post is carried forward, once
# for each post: schedule_rss_tags).

# development_raise(why) ends the call in an error, where a test has it fail:
# this file's fail answers a refusal, so the builtin one is out of reach.
def development_raise(why):
	{}[why]

# qid_search(label, language) -> list or None: mochi.qid.search, or None, as
# Wikidata not answering, for a label a test names in "fail/wikidata" on a
# development server: "*" for every label, else those starting with one of
# its space-separated words, in any case. The lookups of a feed's owner use
# it - a post's categories and AI entities, the owner's tags and interests,
# and a subscriber's tag the owner takes in (tag_drain) - and not the
# subscriber's own lookup of a tag it submits, so a test can have the owner's
# Wikidata fail while the subscriber's answers, both on one server.
def qid_search(label, language):
	failing = development("fail/wikidata", "")
	if failing and (failing == "*" or any([label.lower().startswith(word.lower()) for word in failing.split()])):
		return None
	return mochi.qid.search(label, language)

# development_standin() -> dict: what a test sets as "accounts/standin" on a
# development server, a JSON object answering for the networks a development
# instance cannot reach, empty unless set: "accounts", stand-in accounts
# ({id, type}) the account job covers for the user holding a cursor of the
# first of them (job_accounts), whose notifications are each one's page in
# "notifications", or none (notify_account), and whose likes are checked
# only where "likes" is not false (bluesky_likes_check); "likers", who still
# likes a record (bluesky_likers), by a piece of its address, "" for any
# other, for the stand-in accounts where there are any and for every account
# where not; "reference", true to take a reply's post as its own record
# (bluesky_reference); and "notify", false to read no account's notifications.
def development_standin():
	text = development("accounts/standin", "")
	standin = json.decode(text, None) if text else None
	return standin if type(standin) == "dict" else {}

# development_standing(standin, acc) -> whether acc is one of the stand-in
# accounts standin names.
def development_standing(standin, acc):
	return acc.get("id") in [a.get("id") for a in standin.get("accounts") or [] if type(a) == "dict"]

# How many times in a row a continuation whose part went unanswered is tried
# again before the pull waits for the next resync.
PART_RETRIES = 3

# The newest schema_posts posts the schema carries, and of them, those a
# requester who is not a subscriber may read: none for followers only.
SCHEMA_WINDOW = "select id from posts where feed=? order by created desc limit " + str(schema_posts)
SCHEMA_SHOWN = "select id from posts where feed=? and visibility!='followers' order by created desc limit " + str(schema_posts)

# schema_specs(window) -> each list a schema pages, over the posts window
# selects: the columns a part sends, the rows it reads (bound by two scope
# arguments, the feed twice), the key it is ordered and resumed by, and what a
# row costs in bytes beyond a fixed allowance. Posts go by id; comments by
# when they were made, so a reply follows the comment it answers in every part;
# reactions by what they mark and who made them.
def schema_specs(window):
	return {
		"posts": {"columns": "id, body, data, format, created, updated, edited, up, down, credibility, author, remote, visibility, warning, sensitive, language, pinned, mentions", "source": "posts where feed=? and id in (" + window + ")", "keys": ["id"], "size": "length(cast(body as blob)) + length(cast(data as blob)) + length(cast(warning as blob)) + length(cast(author as blob)) + length(cast(remote as blob)) + length(cast(mentions as blob))"},
		"comments": {"columns": "id, post, parent, subscriber, name, body, format, created, edited, attachment, remote, page, mentions, rowid", "source": "comments where feed=? and post in (" + window + ")", "keys": ["created", "rowid"], "size": "length(cast(body as blob)) + length(cast(name as blob)) + length(cast(remote as blob)) + length(cast(page as blob)) + length(cast(mentions as blob))"},
		"reactions": {"columns": "post, comment, subscriber, name, reaction", "source": "reactions where feed=? and post in (" + window + ")", "keys": ["post", "comment", "subscriber"], "size": "length(cast(name as blob)) + length(cast(reaction as blob))"},
	}

SCHEMA_SPECS = schema_specs(SCHEMA_WINDOW)
SCHEMA_VISIBLE = schema_specs(SCHEMA_SHOWN)
SCHEMA_ORDER = ["posts", "comments", "reactions"]
# The cursor of a schema's first part.
SCHEMA_START = {"list": "posts", "after": []}

# part_cursor(value, specs) -> bool: whether value is a part cursor: the list
# the part starts in, and the key of the last row already sent from it (empty
# at the start of the list).
def part_cursor(value, specs):
	if type(value) != "dict" or len(value) != 2:
		return False
	name = value.get("list")
	if type(name) != "string" or name not in specs:
		return False
	after = value.get("after")
	if type(after) not in ["list", "tuple"]:
		return False
	if after and len(after) != len(specs[name]["keys"]):
		return False
	for key in after:
		if type(key) != "string" or len(key) > PART_KEY:
			return False
	return True

# part_budget() -> what one part may still hold.
def part_budget():
	return {"rows": development("parts/rows", PART_ROWS), "bytes": PART_BYTES, "taken": 0}

# part_take(specs, order, scopes, cursor, budget) -> (lists, next): one bounded
# part from cursor on, the lists taken in order, and the cursor of the part
# after it, or None after the last. scopes holds each list's scope arguments.
def part_take(specs, order, scopes, cursor, budget):
	lists = {}
	for name in order:
		lists[name] = []
	after = list(cursor["after"])
	for name in order[order.index(cursor["list"]):]:
		rows, last = part_list(specs[name], scopes[name], after, budget)
		lists[name] = rows
		if last != None:
			return lists, {"list": name, "after": last}
		after = []
	return lists, None

# part_bounded(reply, order) -> whether a part holds no more rows than a part
# may, across all its lists.
def part_bounded(reply, order):
	rows = 0
	for name in order:
		value = reply.get(name)
		if value != None and type(value) not in ["list", "tuple"]:
			return False
		rows += len(value or [])
	return rows <= development("parts/rows", PART_ROWS)

def event_subscribe(e): # feeds_subscribe_event
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		return

	name = e.content("name")
	if type(name) != "string" or not mochi.text.valid(name, "line"):
		return

	# Private feeds only accept subscribers who already hold view access via an
	# explicit ACL grant. Without this gate any peer could subscribe and be sent
	# all content, since subscribers get implicit view/react/comment access.
	requester = e.header("from")
	if not check_event_access(requester, feed_data["id"], "view"):
		return

	subscriber_register(user_id, feed_data, requester, name)

	# The subscriber pulls the feed's history itself, from the schema; nothing
	# is pushed post by post. This answer tells them the subscription is held,
	# and one whose own pull of the schema never arrived pulls it then
	# (event_sync_complete).
	mochi.message.send(headers(feed_data["id"], requester, "sync/complete"), {"feed": feed_data["id"]})

# subscriber_register records requester as a subscriber of the feed.
def subscriber_register(user_id, feed_data, requester, name):
	# Only a genuinely new subscription re-announces the roster; a peer
	# re-sending subscribe must not make the owner re-emit it each call (#319).
	newly = not mochi.db.exists("select 1 from subscribers where feed=? and id=?", feed_data["id"], requester)

	mochi.db.execute("insert or ignore into subscribers ( feed, id, name ) values ( ?, ?, ? )", feed_data["id"], requester, name)
	# Record them for replay now rather than waiting for the next post to do
	# it, so a gap before that post can still be healed.
	if newly:
		mochi.broadcast.subscriber.add(feed_data["id"], requester)
	mochi.db.execute("update feeds set subscribers=(select count(*) from subscribers where feed=?), updated=? where id=?", feed_data["id"], mochi.time.now(), feed_data["id"])

	if newly:
		feed_update(feed_data)

	# Send WebSocket notification for real-time UI updates
	fingerprint = mochi.entity.fingerprint(feed_data["id"])
	if fingerprint:
		websocket_write(fingerprint, {"type": "feed/update", "feed": feed_data["id"]})

def event_sync_complete(e): # feeds_sync_complete_event
	# The owner answers a subscribe, holding the subscription; from = the feed
	# entity (see send headers above). A subscription whose own pull of the
	# schema never arrived - the owner was unreachable when it was made, or
	# refused it - pulls it now, the owner plainly reachable; feed_completed
	# then marks it whole, and a pull that fails or is held off is asked again
	# (schedule_fill). An owner from before pulls were the rule pushes its
	# history first, which the pull finds held. One reached through no peer and
	# no server learns the peer the answer came by, so the pull, and every
	# later resync, can reach it.
	feed_id = e.header("from")
	if not feed_id:
		return
	row = mochi.db.row("select server, populated from feeds where id=?", feed_id)
	if not row or row["populated"] != 0:
		return
	peer = e.header("peer")
	if not row["server"] and mochi.text.valid(peer, "peer"):
		mochi.db.execute("update feeds set server=? where id=? and server=''", "p2p/" + peer, feed_id)
	if development("fail/fill", False):
		return
	if not request_resync(feed_id, None, False):
		fill_schedule(feed_id)

# feed_completed(feed_id): every part of a schema arrived and is stored, so a
# subscription still filling is whole: what was withheld meanwhile goes, an
# aggregating feed added while it filled (sources_add_feed) copies in the rest
# of its history, and the page leaves its loading state.
def feed_completed(feed_id):
	if development("fail/complete", False):
		return
	filled = mochi.db.execute("update feeds set populated=1 where id=? and populated=0", feed_id) > 0
	mochi.db.execute("delete from withheld where feed=?", feed_id)
	if filled:
		for source in mochi.db.rows("select id, feed from sources where type='feed/posts' and url=? and fetched=0", feed_id) or []:
			ingest_feed_posts(source["id"], source["feed"], feed_id)
			mochi.db.execute("update sources set fetched=? where id=?", mochi.time.now(), source["id"])
		fp = mochi.entity.fingerprint(feed_id)
		if fp:
			websocket_write(fp, {"type": "feed/update", "feed": feed_id})


def event_unsubscribe(e): # feeds_unsubscribe_event
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		return

	member_id = e.header("from")
	feed_id = feed_data["id"]

	# Only a subscriber has a subscription to end.
	if not mochi.db.exists("select 1 from subscribers where feed=? and id=?", feed_id, member_id):
		return

	# Clean up member's reactions
	mochi.db.execute("delete from reactions where feed=? and subscriber=?", feed_id, member_id)

	# Remove from subscribers
	mochi.db.execute("delete from subscribers where feed=? and id=?", feed_id, member_id)
	# Stop serving them replay of this feed's stream as well as new posts.
	mochi.broadcast.subscriber.remove(feed_id, member_id)

	# Leaving changes no access rule. The rules naming the member are the
	# owner's: a block among them must survive the blocked person's own
	# unsubscribe, which any server can send, and an invitee can come back.

	feed_update(feed_data)

	# Send WebSocket notification for real-time UI updates
	fingerprint = mochi.entity.fingerprint(feed_data["id"])
	if fingerprint:
		websocket_write(fingerprint, {"type": "feed/update", "feed": feed_data["id"]})

# Handle tag add submit from a subscriber (received by feed owner)
def event_tag_add_submit(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		return
	tag_submit(feed_data, e.header("from"), e.content("post"), e.content("label"))

# Scheduled step making the tags subscribers added to a feed's posts while
# Wikidata did not answer (the submissions table), now that it may, within a
# budget, one run per feed at a time as schedule_rss_tags runs. A tag it still
# does not answer for waits for the next run.
def schedule_tag_submit(e):
	if e.source != "schedule" or not e.user:
		return
	feed_id = e.data.get("feed", "")
	if not feed_id:
		return
	# Another run waits, and takes these tags.
	if feed_id in submissions_waiting():
		return
	feed_data = feed_by_id(e.user.identity.id, feed_id)
	if not feed_data:
		mochi.db.execute("delete from submissions where feed=?", feed_id)
		return
	# Booked ahead of the work, so a run that dies part way is followed.
	lease = mochi.schedule.after("schedule_tag_submit", {"feed": feed_id}, CATEGORY_LEASE)
	deadline = mochi.time.now() + CATEGORY_BUDGET
	unanswered = 0
	# Each tag once, however many subscribers added it.
	for row in mochi.db.rows("select post, label, min(since) as since from submissions where feed=? group by post, label order by min(rowid) limit ?", feed_id, CATEGORY_POSTS) or []:
		if mochi.time.now() >= deadline:
			break
		# Only this tag waits: Wikidata may yet answer for the others.
		if tag_drain(feed_data, row["post"], row["label"]):
			since = int(row["since"])
			unanswered = min(unanswered, since) if unanswered else since
	mochi.schedule.cancel(lease.id)
	if mochi.db.exists("select 1 from submissions where feed=?", feed_id) and feed_id not in submissions_waiting():
		mochi.schedule.after("schedule_tag_submit", {"feed": feed_id}, wikidata_wait(unanswered) if unanswered else 5)

# submissions_waiting answers the feeds a schedule_tag_submit run waits for.
def submissions_waiting():
	waiting = {}
	for se in mochi.schedule.list():
		if se.event == "schedule_tag_submit":
			waiting[se.data.get("feed", "")] = True
	return waiting

# tag_submit makes the tag a subscriber (sender_id) added to a post of the
# feed, answering any outcome but a new tag with what the feed holds. Each
# waits in the submissions table until Wikidata answers for it (tag_drain):
# refused, it would be taken back from the subscriber.
def tag_submit(feed_data, sender_id, post_id, label):
	feed_id = feed_data["id"]
	if not post_id or not label:
		return

	# Verify post exists
	if not mochi.db.exists("select 1 from posts where id=? and feed=?", post_id, feed_id):
		return

	label = validate_tag(label)
	if not label or not tag_allowed(feed_data, sender_id, post_id, label):
		return

	mochi.db.execute("insert or ignore into submissions (post, label, feed, author, since) values (?, ?, ?, ?, ?)",
		post_id, label, feed_id, sender_id, mochi.time.now())
	# Booked whenever none waits, so no row is left without a run; a run books
	# its own successor.
	if tag_drain(feed_data, post_id, label) and feed_id not in submissions_waiting():
		mochi.schedule.after("schedule_tag_submit", {"feed": feed_id}, WIKIDATA_RETRY)

# tag_drain makes the tag of a label subscribers added to a post (its
# submissions rows), answering each whose tag is not made, and answers True
# while Wikidata does not answer for it, leaving them to wait until a day
# after it first did not. The label is looked up before their rows are taken,
# so one who takes it back meanwhile is not given it.
def tag_drain(feed_data, post_id, label):
	feed_id = feed_data["id"]
	if not mochi.db.exists("select 1 from posts where id=? and feed=?", post_id, feed_id):
		mochi.db.execute("delete from submissions where feed=? and post=?", feed_id, post_id)
		return False
	taken = development("races/taken", "")
	if taken and label.startswith(taken):
		mochi.db.execute("delete from submissions where post=? and label=?", post_id, label)
	results = qid_search(label, "en")
	if results == None:
		first =mochi.db.row("select min(since) as since from submissions where feed=? and post=? and label=?", feed_id, post_id, label)
		if first and first["since"] != None and mochi.time.now() - first["since"] < WIKIDATA_PATIENCE:
			return True
	authors = []
	for row in mochi.db.rows("select author from submissions where feed=? and post=? and label=? order by rowid", feed_id, post_id, label) or []:
		if mochi.db.execute("delete from submissions where feed=? and post=? and label=? and author=?", feed_id, post_id, label, row["author"]):
			authors.append(row["author"])
	# Past a day, one Wikidata still does not answer for is given up as one
	# with no match.
	for author in authors:
		if tag_allowed(feed_data, author, post_id, label):
			tag_make(feed_data, author, post_id, label, results)
	return False

# tag_allowed answers whether a subscriber's tag of a label may be made on a
# post: they subscribe at the level that adds content (a tag is shared state
# every subscriber's copy shows), and the post holds no tag of the label.
# Their copy already holds the tag, so one refused is answered with what this
# feed holds (tag_refuse).
def tag_allowed(feed_data, sender_id, post_id, label):
	feed_id = feed_data["id"]
	if not get_feed_subscriber(feed_data, sender_id):
		return False
	if not check_event_access(sender_id, feed_id, "comment") or mochi.db.exists("select 1 from tags where object=? and label=?", post_id, label):
		tag_refuse(feed_id, sender_id, post_id, label)
		return False
	return True

# tag_make makes a subscriber's tag of the Wikidata entity its label names
# (results) and tells every subscriber, refusing one naming none or an entity
# the post is tagged with already.
def tag_make(feed_data, sender_id, post_id, label, results):
	feed_id = feed_data["id"]
	if not results:
		tag_refuse(feed_id, sender_id, post_id, label)
		return
	qid = results[0]["qid"]

	# Deduplicate by QID — another tag on this post may already cover the same entity
	if mochi.db.exists("select 1 from tags where object=? and qid=?", post_id, qid):
		tag_refuse(feed_id, sender_id, post_id, label)
		return

	tag_id = mochi.uid()
	mochi.db.execute("insert into tags (id, object, label, qid, author) values (?, ?, ?, ?, ?)", tag_id, post_id, label, qid, sender_id)

	# Broadcast to all subscribers
	broadcast_event(feed_id, "tag/add", {"id": tag_id, "object": post_id, "label": label, "qid": qid, "source": "manual", "author": sender_id})
	broadcast_websocket(feed_id, {"type": "tag/add", "feed": feed_id, "post": post_id, "tag": {"id": tag_id, "label": label, "qid": qid, "source": "manual"}, "sender": sender_id})

# Handle tag remove submit from a subscriber (received by feed owner)
def event_tag_remove_submit(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		return
	feed_id = feed_data["id"]
	sender_id = e.header("from")
	post_id = e.content("post")
	tag_id = e.content("tag")
	if not tag_id:
		return

	# The tag's post must belong to this feed - matches event_tag_add_submit.
	if not post_id or not mochi.db.exists("select 1 from posts where id=? and feed=?", post_id, feed_id):
		return

	# Verify sender is a subscriber, at the level that adds content (see
	# event_tag_add_submit).
	sub_data = get_feed_subscriber(feed_data, sender_id)
	if not sub_data:
		return

	# Look up canonical ID by label before deleting — the subscriber's temp ID
	# may differ from the owner's canonical ID when add-then-remove happens
	# before P2P reconciliation completes.
	label = e.content("label")
	canonical = None
	if label:
		canonical = mochi.db.row("select id, label, author from tags where object=? and label=?", post_id, label)
	if not canonical:
		canonical = mochi.db.row("select id, label, author from tags where id=? and object=?", tag_id, post_id)
	if not canonical:
		# A tag of theirs still waiting for Wikidata is not made after all.
		waiting = validate_tag(label)
		if waiting:
			mochi.db.execute("delete from submissions where post=? and label=? and author=?", post_id, waiting, sender_id)
		return
	canonical_id = canonical["id"]

	# A subscriber removes the tags they added, on the level that adds
	# content; the owner's, the AI's and anyone else's take the owner or a
	# manager. The subscriber's copy has already dropped the tag, so a refusal
	# is answered with it (tag_refuse).
	if not check_event_access(sender_id, feed_id, "comment") or (canonical["author"] != sender_id and not check_event_access(sender_id, feed_id, "manage")):
		tag_refuse(feed_id, sender_id, post_id, canonical["label"])
		return

	mochi.db.execute("delete from tags where id=? and object=?", canonical_id, post_id)

	# Broadcast with canonical ID and label so subscribers can match their local tags
	broadcast_event(feed_id, "tag/remove", {"id": canonical_id, "object": post_id, "label": label})
	broadcast_websocket(feed_id, {"type": "tag/remove", "feed": feed_id, "post": post_id, "tag": canonical_id, "sender": sender_id})

# tag_refuse answers a subscriber whose tag change this feed did not take,
# with the tag as the feed holds it under that label, or none. Their copy
# applied the change before asking (action_tags_add, action_tags_remove), so
# without the answer it kept a tag nobody else has, or lost one everyone else
# still has. Sent only to a subscriber, once per change they sent.
def tag_refuse(feed_id, sender_id, post_id, label):
	tag = mochi.db.row("select id, label, qid, relevance, source, author from tags where object=? and label=?", post_id, label)
	mochi.message.send(headers(feed_id, sender_id, "tag/refused"), {"post": post_id, "label": label, "tag": tag})

# Handle tag/refused from a feed's owner (tag_refuse): the subscriber's copy of
# the tag under the label becomes the owner's - restored when the owner still
# holds it, gone when it does not.
def event_tag_refused(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data or owned(feed_data["id"]):
		return
	feed_id = feed_data["id"]
	post_id = e.content("post")
	label = e.content("label")
	label = validate_tag(label) if type(label) == "string" else None
	if type(post_id) != "string" or not post_id or not label:
		return
	if not mochi.db.exists("select 1 from posts where id=? and feed=?", post_id, feed_id):
		return
	# The owner's tag is read as event_tag_add reads one: its relevance held
	# to the range, its id, qid, source and author text, and its source one a
	# tag can have. A message carrying one that is not is dropped whole.
	tag = e.content("tag")
	if tag != None:
		if type(tag) != "dict" or tag.get("label") != label:
			return
		for key in ("id", "qid", "source", "author"):
			if tag.get(key) != None and type(tag.get(key)) != "string":
				return
		if not tag.get("id"):
			return
	fingerprint = mochi.entity.fingerprint(feed_id)
	held = mochi.db.row("select id from tags where object=? and label=?", post_id, label)
	mochi.db.execute("delete from tags where object=? and label=?", post_id, label)
	if tag:
		source = tag_source(tag.get("source"))
		relevance = clamped_relevance(tag.get("relevance"))
		mochi.db.execute("insert or ignore into tags (id, object, label, qid, relevance, source, author) values (?, ?, ?, ?, ?, ?, ?)",
			tag["id"], post_id, label, tag.get("qid") or "", relevance, source, tag.get("author") or "")
		if fingerprint:
			websocket_write(fingerprint, {"type": "tag/add", "feed": feed_id, "post": post_id, "tag": {"id": tag["id"], "label": label, "source": source, "relevance": relevance}})
	elif held and fingerprint:
		websocket_write(fingerprint, {"type": "tag/remove", "feed": feed_id, "post": post_id, "tag": held["id"]})

# Handle tag add event from feed owner.
# Kept for backward compatibility with senders that still emit one
# event per tag; new AI tag passes emit tag/add/batch.
def event_tag_add(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		return
	tag_id = e.content("id")
	object_id = e.content("object")
	label = e.content("label")
	if not tag_id or not object_id or not label:
		return
	# The tagged post must belong to the sending feed - otherwise a subscribed
	# feed could tag posts in another of the user's feeds.
	if not mochi.db.exists("select 1 from posts where id=? and feed=?", object_id, feed_data["id"]):
		return
	qid = tag_text(e.content("qid"))
	relevance = clamped_relevance(e.content("relevance"))
	source = tag_source(e.content("source"))
	author = e.content("author") or ""
	if type(author) != "string":
		author = ""
	# If we already have this tag locally (e.g. subscriber added it before owner broadcast),
	# update to the owner's canonical ID so removes stay in sync across P2P.
	existing = mochi.db.row("select id from tags where object=? and label=?", object_id, label)
	if existing:
		if existing["id"] != tag_id:
			mochi.db.execute("update tags set id=?, qid=?, relevance=?, source=?, author=? where id=?", tag_id, qid, relevance, source, author, existing["id"])
	else:
		mochi.db.execute("insert or ignore into tags (id, object, label, qid, relevance, source, author) values (?, ?, ?, ?, ?, ?, ?)", tag_id, object_id, label, qid, relevance, source, author)
	# Re-score post when AI tags arrive (tags may come after the post)
	if source == "ai" and qid:
		score_posts_for_viewer([object_id], user_id)

	fingerprint = mochi.entity.fingerprint(feed_data["id"])
	if fingerprint:
		websocket_write(fingerprint, {"type": "tag/add", "feed": feed_data["id"], "post": object_id, "tag": {"id": tag_id, "label": label, "source": source, "relevance": relevance}})

# Batched tag/add. One broadcast carries every tag added in a single
# AI tag pass on the owner. Cuts per-pass queue cost from N tags x
# subscribers to 1 x subscribers (task #99). The local apply, rescore,
# and WebSocket fanout mirror event_tag_add per item.
def event_tag_add_batch(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		return
	items = e.content("items")
	if not listlike(items):
		return
	fingerprint = mochi.entity.fingerprint(feed_data["id"])
	rescore_posts = []
	rescore_seen = {}
	for item in items:
		# An item that is not one is skipped, not the batch.
		if type(item) != "dict":
			continue
		tag_id = item.get("id", "")
		object_id = item.get("object", "")
		label = item.get("label", "")
		if not tag_id or not object_id or not label:
			continue
		# The tagged post must belong to the sending feed (see event_tag_add).
		if not mochi.db.exists("select 1 from posts where id=? and feed=?", object_id, feed_data["id"]):
			continue
		qid = tag_text(item.get("qid"))
		relevance = clamped_relevance(item.get("relevance"))
		source = tag_source(item.get("source"))
		existing = mochi.db.row("select id from tags where object=? and label=?", object_id, label)
		if existing:
			if existing["id"] != tag_id:
				mochi.db.execute("update tags set id=?, qid=?, relevance=?, source=? where id=?", tag_id, qid, relevance, source, existing["id"])
		else:
			mochi.db.execute("insert or ignore into tags (id, object, label, qid, relevance, source) values (?, ?, ?, ?, ?, ?)", tag_id, object_id, label, qid, relevance, source)
		if source == "ai" and qid and object_id not in rescore_seen:
			rescore_seen[object_id] = True
			rescore_posts.append(object_id)
		if fingerprint:
			websocket_write(fingerprint, {"type": "tag/add", "feed": feed_data["id"], "post": object_id, "tag": {"id": tag_id, "label": label, "source": source, "relevance": relevance}})
	# One re-score per unique post, not per tag - 5x cheaper for a
	# typical AI pass that resolves 5 tags for the same post.
	if rescore_posts:
		score_posts_for_viewer(rescore_posts, user_id)

# Handle tag remove event from feed owner
def event_tag_remove(e):
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("from"))
	if not feed_data:
		return
	tag_id = e.content("id")
	if not tag_id:
		return
	object_id = e.content("object")
	label = e.content("label")
	# Only touch tags on a post that belongs to the sending feed. Without this a
	# subscribed feed could delete tags on another of the user's feeds, or - via
	# the bare tag id - any tag at all.
	if not object_id or not mochi.db.exists("select 1 from posts where id=? and feed=?", object_id, feed_data["id"]):
		return
	mochi.db.execute("delete from tags where id=? and object=?", tag_id, object_id)
	if label:
		mochi.db.execute("delete from tags where object=? and label=?", object_id, label)
	fingerprint = mochi.entity.fingerprint(feed_data["id"])
	if fingerprint:
		websocket_write(fingerprint, {"type": "tag/remove", "feed": feed_data["id"], "post": object_id, "tag": tag_id})

# Handle notification that a feed has been deleted by its owner, or that the
# owner removed us from it
def event_deleted(e):
	# Derive the target from the claim-verified sender only. Trusting
	# e.content("feed") let any peer name an unrelated feed - including one this
	# user owns - and erase its posts, roster, tokens and feed row. The sender may
	# only tear down its own subscription copy here.
	feed_id = e.header("from")
	if not feed_id:
		return

	# Act only on a feed we actually hold, and never on one we own: an owner's
	# authoritative data must not be purgeable by an inbound event (event_update
	# guards the same way).
	feed = mochi.db.row("select * from feeds where id=?", feed_id)
	if not feed or owned(feed_id):
		return

	# Delete local subscription data for this feed
	feed_drop(feed_id)
	# The same teardown serves a removal (subscriber_drop sends it with a
	# reason), so a subscriber on an older release still purges. The reason is
	# the owner's word and decides only what the page and the notification say.
	removed = e.content("reason") == "removed"
	fingerprint = mochi.entity.fingerprint(feed_id)
	if fingerprint:
		websocket_write(fingerprint, {"type": "feed/removed" if removed else "feed/deleted", "feed": feed_id})
	# Its notifications point at rows that no longer exist.
	mochi.service.call("notifications", "delete/object", feed_id)
	if removed:
		send_notification(feed_id, "member/removed", mochi.app.label("notifications.title.removed", name=feed["name"]), mochi.app.label("notifications.body.removed"), feed_id, "/feeds/")

def event_update(e): # feeds_update_event
	feed_id = e.header("from")
	feed = mochi.db.row("select * from feeds where id=?", feed_id)
	if not feed or owned(feed_id):
		return

	# Handle name update. Validate as a name and let mochi.text.valid bound the
	# length, matching the HTTP path - a peer must not write a control-char or
	# multi-KB name into every subscriber's row (#314).
	name = e.content("name")
	if name != None:
		if mochi.text.valid(name, "name"):
			mochi.db.execute("update feeds set name=?, updated=? where id=?", name, mochi.time.now(), feed_id)
		return

	# Handle privacy update: the feed made public or private by its owner.
	privacy = e.content("privacy")
	if privacy != None:
		if privacy in ["public", "private"]:
			mochi.db.execute("update feeds set privacy=?, updated=? where id=?", privacy, mochi.time.now(), feed_id)
		return

	# Handle banner update, capped to the HTTP path's 10000 (#314).
	banner = e.content("banner")
	if banner != None:
		if type(banner) == "string":
			mochi.db.execute("update feeds set banner=?, updated=? where id=?", banner[:10000], mochi.time.now(), feed_id)
		return

	# Handle subscriber count update. feed_update sends the count as a number,
	# so it arrives as an int; str() it before mochi.text.valid, which accepts
	# only strings and raises on anything else. A present-but-empty field
	# coerces to "0" - the default applies only when the field is absent.
	subscribers = str(e.content("subscribers", 0) or 0)
	if not mochi.text.valid(subscribers, "natural"):
		mochi.log.info("Feed dropping update with invalid number of subscribers '%s'", subscribers)
		return

	mochi.db.execute("update feeds set subscribers=?, updated=? where id=?", int(subscribers), mochi.time.now(), feed_id)

# VIEW PARTS
#
# Core decodes at most 10,000 elements in one array and 100 MB on one stream,
# each read within 30 seconds, so a page of a busy feed - every reaction and
# comment of up to 100 posts - cannot travel as one reply. A view request
# carrying `part` (a cursor) is answered in parts: the first holds the posts
# without their reactions and comments, and each after it at most VIEW_ROWS
# reactions and comments of those posts, about VIEW_BYTES bytes, in key order,
# with `next` naming the cursor of the part after it. The last part carries no
# `next`. A request without `part` gets the whole page, as owners before parts
# answered every one, and a requester takes a reply without the `part` echo as
# whole.
VIEW_ROWS = 1000
VIEW_BYTES = 8388608
# The most parts a requester follows: core allows an app 600 remote calls a
# minute to one target.
VIEW_PARTS = 500
# The bytes one attachment row is counted as.
VIEW_ATTACHMENT = 1024
# The seconds a requester spends gathering a page's parts, well under the 30 a
# client waits on the action it runs in, and the most bytes it holds across
# them: what one whole reply could carry before parts. Past either it refuses
# the page.
VIEW_TIME = 20
VIEW_GATHERED = 104857600
VIEW_KEYS = {"posts": [], "reactions": ["post", "comment", "subscriber"], "comments": ["id"]}
VIEW_LISTS = ["reactions", "comments"]

# view_cursor(value) -> bool: whether value is a part cursor: the list the part
# starts in, and the key of the last row already sent from it (empty at the
# start of the list).
def view_cursor(value):
	if type(value) != "dict" or len(value) != 2:
		return False
	name = value.get("list")
	if type(name) != "string" or name not in VIEW_KEYS:
		return False
	after = value.get("after")
	if type(after) not in ["list", "tuple"]:
		return False
	if after and len(after) != len(VIEW_KEYS[name]):
		return False
	for key in after:
		if type(key) != "string" or len(key) > PART_KEY:
			return False
	return True

# The most bytes a cursor key holds, in a view's parts and a schema's alike. A
# row whose key is longer could not be resumed after, so the owner never pages
# one.
PART_KEY = 256

# part_compare(keys, values, last) -> (condition, args): rows whose key sorts
# after values, or, with last, at or before them.
def part_compare(keys, values, last=False):
	clauses = []
	args = []
	for index in range(len(keys)):
		terms = []
		for earlier in range(index):
			terms.append(keys[earlier] + "=?")
			args.append(values[earlier])
		final = index == len(keys) - 1
		terms.append(keys[index] + ("<=?" if last and final else ("<?" if last else ">?")))
		args.append(values[index])
		clauses.append("(" + " and ".join(terms) + ")")
	return "(" + " or ".join(clauses) + ")", args

# part_list(spec, scope, after, budget) -> (rows, key): one list's share of a
# part, a view's or a schema's, and the key to resume it from, or None when the
# list is done. spec names the columns a part sends, the rows it reads (bound
# by the scope arguments), the key it is ordered and resumed by, and what a row
# costs in bytes beyond a fixed allowance. The part's first row always fits, so
# a row larger than the byte budget travels alone; the resume key is the last
# row sent, not the last row sized, so a row written between the two queries
# is never stepped over, and the list is done only when every row sized was
# sent. A row whose key a cursor cannot carry is never paged.
def part_list(spec, scope, after, budget):
	if budget["rows"] <= 0:
		return [], list(after)
	keys = spec["keys"]
	source = spec["source"]
	size = spec["size"]
	beyond, beyond_args = ("1=1", []) if not after else part_compare(keys, after)
	fits = " and ".join(["length(cast(" + k + " as blob))<=?" for k in keys])
	fits_args = [PART_KEY] * len(keys)
	order = ", ".join(keys)
	sizes = mochi.db.rows("select " + order + ", 64 + " + size + " as size from " + source + " and " + beyond + " and " + fits + " order by " + order + " limit ?", *(scope + beyond_args + fits_args + [budget["rows"] + 1])) or []
	count = 0
	for row in sizes:
		if budget["rows"] <= 0:
			break
		if budget["taken"] > 0 and row["size"] > budget["bytes"]:
			break
		budget["rows"] -= 1
		budget["bytes"] -= row["size"]
		budget["taken"] += 1
		count += 1
	rows = []
	if count:
		upto, upto_args = part_compare(keys, [sizes[count - 1][k] for k in keys], True)
		rows = list(mochi.db.rows("select " + spec["columns"] + " from " + source + " and " + beyond + " and " + upto + " and " + fits + " order by " + order + " limit ?", *(scope + beyond_args + upto_args + fits_args + [max(count - 1, 1) if development("parts/short", False) else count])) or [])
	if count >= len(sizes) and len(rows) >= count:
		return rows, None
	if rows:
		return rows, [str(rows[-1][k]) for k in keys]
	if count:
		return rows, [str(sizes[count - 1][k]) for k in keys]
	return rows, list(after)

# view_items(e, feed_id, part): a part after the first, holding the reactions
# and comments of the posts the first part carried, which the requester names.
# Comments travel flat and formatted as feed_comments formats them for a remote
# viewer; the requester hangs the reactions on them and builds the tree. hidden
# keeps the named posts to those the requester may see (visibility_sql).
def view_items(e, feed_id, part, hidden):
	named = e.content("posts")
	if type(named) not in ["list", "tuple"] or len(named) > 101:
		e.stream.write({"error": "errors.invalid_data", "code": 400})
		return
	ids = [i for i in named if type(i) == "string" and i]
	held = []
	if ids:
		held = [r["id"] for r in mochi.db.rows("select id from posts where feed=? and id in (" + ",".join(["?" for _ in ids]) + ")" + hidden, feed_id, *ids) or []]
	reply = {"reactions": [], "comments": [], "part": part}
	if not held:
		e.stream.write(reply)
		return
	marks = ",".join(["?" for _ in held])
	scope = [feed_id] + held
	specs = {
		"reactions": {"columns": REACTION_COLUMNS, "source": "reactions where feed=? and post in (" + marks + ") and reaction!=''", "keys": VIEW_KEYS["reactions"], "size": "length(cast(name as blob))"},
		"comments": {"columns": COMMENT_COLUMNS, "source": "comments where feed=? and post in (" + marks + ")", "keys": VIEW_KEYS["comments"], "size": "length(cast(body as blob)) + length(cast(name as blob))"},
	}
	budget = {"rows": development("views/rows", VIEW_ROWS), "bytes": VIEW_BYTES, "taken": 0}
	after = list(part["after"])
	next = None
	for name in VIEW_LISTS[VIEW_LISTS.index(part["list"]):]:
		rows, last = part_list(specs[name], scope, after, budget)
		reply[name] = rows
		if last != None:
			next = {"list": name, "after": last}
			break
		after = []

	# Each comment's attachments ride inside it, charged to the bytes left; a
	# comment whose attachments overrun them waits for the next part.
	comments = reply["comments"]
	attached = attachment_list_many([c["id"] for c in comments], feed_id, kind="comment") if comments else {}
	anchors = attachment_get_many([c.get("attachment", "") for c in comments]) if comments else {}
	kept = []
	for c in comments:
		attachments = (attached.get(c["id"]) or [])[:attachment_object_maximum]
		cost = VIEW_ATTACHMENT * len(attachments)
		if kept and cost > budget["bytes"]:
			next = {"list": "comments", "after": [kept[-1]["id"]]}
			break
		budget["bytes"] -= cost
		c["feed_fingerprint"] = mochi.entity.fingerprint(c["feed"])
		if c.get("format", "text") == "markdown":
			c["body_markdown"] = mochi.text.markdown(c["body"])
		c["user"] = ""
		c["attachments"] = attachments
		anchor = anchors.get(c.get("attachment", "")) if c.get("attachment", "") else None
		c["attachment_name"] = (anchor.get("caption") or anchor.get("name", "")) if anchor else ""
		c["attachment_caption"] = anchor.get("caption", "") if anchor else ""
		c["my_reaction"] = ""
		kept.append(c)
	reply["comments"] = kept
	if next:
		reply["next"] = next
	e.stream.write(development_answer("items", reply))

# view_gather(feed_id, params, peer) -> the owner's answer to a view request,
# asked for in parts: each post given its reactions and comment tree, as a
# whole page carries them. An owner that predates parts answers whole; a page
# whose parts stopped short, ran past VIEW_TIME or held more than
# VIEW_GATHERED bytes is an error, never a short page.
def view_gather(feed_id, params, peer):
	started = mochi.time.now()
	first = mochi.remote.request(feed_id, "feeds", "view", dict(params, part={"list": "posts", "after": []}), peer)
	if type(first) != "dict":
		return {"error": "errors.remote", "code": 502}
	if first.get("error") or first.get("part") == None:
		return first
	failed = {"error": "errors.remote", "code": 502}
	posts = [p for p in (first.get("posts") or []) if type(p) == "dict" and type(p.get("id")) == "string"]
	ids = [p["id"] for p in posts]
	reactions = []
	comments = []
	part = first.get("next")
	held = len(str(first))
	budget = development("views/time", VIEW_TIME)
	rows = development("views/rows", VIEW_ROWS)
	gathered = development("views/gathered", VIEW_GATHERED)
	for _ in range(VIEW_PARTS):
		if part == None:
			break
		if not view_cursor(part) or mochi.time.now() - started >= budget:
			return failed
		reply = mochi.remote.request(feed_id, "feeds", "view", dict(params, part=part, posts=ids), peer)
		if type(reply) != "dict" or reply.get("error") or reply.get("part") == None:
			return failed
		if type(reply.get("reactions")) not in ["list", "tuple"] or type(reply.get("comments")) not in ["list", "tuple"]:
			return failed
		if len(reply["reactions"]) + len(reply["comments"]) > rows:
			return failed
		held += len(str(reply))
		if held > gathered:
			return failed
		reactions.extend(reply["reactions"])
		comments.extend(reply["comments"])
		part = reply.get("next")
	if part != None:
		return failed

	# Keyed on strings alone: a row naming its post or comment with another type
	# hangs on nothing rather than raising on an unhashable key.
	marks = {}
	for r in reactions:
		if type(r) == "dict" and type(r.get("post")) == "string" and type(r.get("comment") or "") == "string":
			marks.setdefault((r["post"], r.get("comment") or ""), []).append(r)
	threads = {}
	for c in comments:
		if type(c) == "dict" and type(c.get("id")) == "string" and type(c.get("post")) == "string":
			c["reactions"] = marks.get((c["post"], c["id"]), [])
			threads.setdefault(c["post"], []).append(c)
	for p in posts:
		p["reactions"] = marks.get((p["id"], ""), [])
		p["comments"] = view_tree(threads.get(p["id"], []))
	first["posts"] = posts
	first.pop("part", None)
	first.pop("next", None)
	return first

# view_tree(comments) -> a post's comment tree from its comments gathered flat:
# newest first among siblings, as feed_comments orders them. Each id is placed
# once and the walk has a depth cap: the rows are the owner's word, and `parent`
# is not a foreign key, so a hostile chain can point anywhere. Sorting and
# grouping read only values of the type they compare, so a row of another shape
# cannot raise.
def view_tree(comments):
	children = {}
	seen = {}
	for c in sorted(comments, key=lambda c: view_number(c.get("created")), reverse=True):
		parent = c.get("parent")
		if type(parent) != "string":
			parent = ""
		if c["id"] in seen or parent == c["id"]:
			continue
		seen[c["id"]] = True
		children.setdefault(parent, []).append(c)
	placed = {}

	def branch(parent_id, depth):
		if depth > 100:
			return []
		out = []
		for c in children.get(parent_id, []):
			if c["id"] in placed:
				continue
			placed[c["id"]] = True
			c["children"] = branch(c["id"], depth + 1)
			out.append(c)
		return out

	return branch("", 0)

# view_number(value) -> value when it is a number, else 0: an owner's field a
# requester sorts on.
def view_number(value):
	return value if type(value) in ["int", "float"] else 0

# Handle view request from non-subscriber (stream-based request/response)
def event_view(e):
	feed_id = e.header("to")

	# Get entity info (no user restriction) - for feeds we own
	entity = mochi.entity.info(feed_id)
	if not entity or entity.get("class") != "feed":
		e.stream.write({"error": "errors.feed_not_found", "code": 404})
		return

	feed_name = entity.get("name", "")
	feed_fingerprint = entity.get("fingerprint", mochi.entity.fingerprint(feed_id))
	feed_privacy = entity.get("privacy", "public")

	requester = e.header("from")
	if not check_event_access(requester, feed_id, "view"):
		e.stream.write({"error": "errors.feed_is_private", "code": 403})
		return

	# NOTE: We do NOT auto-subscribe viewers. Permissions are determined solely by
	# check_event_access which respects ACLs like "+" (Authenticated users).
	# Users must explicitly subscribe to receive updates.

	# A followers-only post is for subscribers, as the feed's pages and its
	# schema keep it: a viewer who has not subscribed is sent neither it nor
	# its comments and reactions.
	subscribed = mochi.db.exists("select 1 from subscribers where feed=? and id=?", feed_id, requester)
	hidden = visibility_sql("", requester, subscribed)

	# A part of the page. The gate above runs for every part, so a peer that
	# loses view access stops at its next part.
	part = e.content("part")
	if part != None:
		if not view_cursor(part):
			e.stream.write({"error": "errors.invalid_data", "code": 400})
			return
		if part["list"] != "posts":
			view_items(e, feed_id, part, hidden)
			return

	# Read optional query parameters from P2P request. Stream events carry
	# the payload via e.content() - e.data exists only on schedule events.
	post_id = e.content("post", "")
	limit = 20
	limit_str = e.content("limit", "")
	if limit_str and mochi.text.valid(str(limit_str), "natural"):
		limit = min(int(limit_str), 100)
	# Newest first whatever the sort, resuming after the post the cursor names.
	cursor = page_cursor(e.content("cursor", ""), e.content("before", ""), False)
	if cursor == False:
		e.stream.write({"error": "errors.invalid_data", "code": 400})
		return
	page_filter, page_args = page_where(cursor)
	# Only the posts carrying this tag, when the viewer filters by one.
	tag = filter_tag(e.content("tag", ""))

	# Get posts for this feed
	if post_id:
		posts = mochi.db.rows("select * from posts where id=? and feed=?" + hidden, post_id, feed_id)
	elif tag:
		posts = mochi.db.rows("select * from posts where feed=? and exists (select 1 from tags t where t.object=posts.id and lower(t.label)=?)" + hidden + page_filter + " order by created desc, id desc limit ?", [feed_id, tag] + page_args + [limit + 1])
	else:
		posts = mochi.db.rows("select * from posts where feed=?" + hidden + page_filter + " order by created desc, id desc limit ?", [feed_id] + page_args + [limit + 1])

	has_more = not post_id and len(posts) > limit
	if has_more:
		posts = posts[:limit]

	# Format posts with comments and reactions
	formatted_posts = []
	for post in posts:
		# Never the read column: it is this owner's reading history, and the
		# viewer is someone else; nor the owner's ranking internals.
		post_data = post_projected(post, False, True)
		post_data["feed_fingerprint"] = feed_fingerprint
		post_data["feed_name"] = feed_name
		if post.get("format", "markdown") == "markdown":
			post_data["body_markdown"] = mochi.text.markdown(post["body"])
		post_data["attachments"] = post_attachments(post["id"], feed_id)
		# Decode JSON data field
		post_data["data"] = post_data_read(post_data.get("data"))
		post_data["my_reaction"] = ""
		if part != None:
			# The parts after this one carry them.
			post_data["reactions"] = []
			post_data["comments"] = []
		else:
			post_data["reactions"] = mochi.db.rows("select " + REACTION_COLUMNS + " from reactions where post=? and comment='' and reaction!=''", post["id"])
			# None, not e.user: on a stream event e.user is the recipient (this
			# feed's owner), and feed_comments treats its argument as the viewer
			# - stamping comment["user"], my_reaction and the reaction filter with
			# it. A remote viewer has no local reaction state.
			post_data["comments"] = feed_comments(None, post_data)
		# Raw tags only: a remote viewer's interests live on their own host, so
		# enriching here would colour their tags by this owner's interests.
		# action_view enriches for local viewers.
		post_data["tags"] = mochi.db.rows("select id, label, qid, source, relevance from tags where object=?", post["id"]) or []
		# Add source attribution: its name and type, never the address as the
		# owner entered it, which may carry a key (the item's own link is in
		# data.rss).
		source_post = mochi.db.row("select s.name, s.type from source_posts sp join sources s on sp.source = s.id where sp.post=?", post["id"])
		if source_post:
			post_data["source"] = {"name": source_post["name"], "url": "", "type": source_post["type"]}
		elif post_data["data"].get("rss", {}).get("source"):
			rss = post_data["data"]["rss"]
			post_data["source"] = {"name": rss["source"], "url": rss.get("link", ""), "type": "rss"}
		post_data["copies"] = copies_present(post["id"])
		formatted_posts.append(post_data)

	# Calculate permissions for the requester
	permissions = {
		"view": True,
		"react": check_event_access(requester, feed_id, "react"),
		"comment": check_event_access(requester, feed_id, "comment"),
		"manage": False,  # Remote users cannot manage
	}

	next_cursor = None
	page = None
	if has_more and len(formatted_posts) > 0:
		next_cursor, page = page_next(formatted_posts, False, 0, 0, limit)

	# Get banner for remote viewers
	feed_row = mochi.db.row("select banner from feeds where id=?", feed_id)
	banner = feed_row["banner"] if feed_row else ""
	banner_html = mochi.text.markdown(banner) if banner else ""

	subscribers = mochi.db.row("select subscribers from feeds where id=?", feed_id)
	reply = {
		"name": feed_name,
		"fingerprint": feed_fingerprint,
		"privacy": feed_privacy,
		"subscribers": subscribers["subscribers"] if subscribers else 0,
		"banner": banner,
		"banner_html": banner_html,
		"posts": formatted_posts,
		"permissions": permissions,
		"hasMore": has_more,
		"nextCursor": next_cursor,
		"cursor": page,
	}
	if part != None:
		reply["part"] = part
		if formatted_posts:
			reply["next"] = {"list": "reactions", "after": []}
	e.stream.write(development_answer("posts", reply))

# Handle attachment view request (stream-based request/response)
def event_attachment_fetch(e):
	# The library runs the responder sequence (requester from the signed header,
	# authorize, bind, serve); the callbacks decide view access and that the
	# attachment belongs to this feed. `to` is routing only - for a commenter-held
	# upload it is the user's identity - so the feed comes from the requested row.
	id = e.content("id")
	feed = ""
	if attachment_identifier(id):
		row = attachment_row(id)
		if row:
			if row.get("kind") == "comment":
				obj = mochi.db.row("select feed from comments where id=?", row["object"])
			else:
				obj = mochi.db.row("select feed from posts where id=?", row["object"])
			if obj:
				feed = obj["feed"]
	feed_row = mochi.db.row("select * from feeds where id=?", feed) if feed else None

	def authorize(sender, container):
		# The feed's own entity may always fetch bytes bound to it - that is
		# the owner taking a commenter's upload in (attachment_accept / adopt).
		if sender == container:
			return True
		# Access is grants plus subscription, never the feed's privacy field -
		# that decides directory publication only. A public feed carries the
		# wildcard view grant creation writes, so it passes this same check.
		return check_event_access(sender, container, "view")

	# Bound to a post or comment of the feed the requester may see: a
	# followers-only post's files go to its subscribers and the feed's own
	# entity alone (post_viewable).
	sender = e.header("from")
	subscribed = bool(feed) and (sender == feed or viewer_subscribed(sender, feed, False))
	def bound(obj, kind):
		return post_viewable(feed, obj, kind, sender, subscribed)

	attachment_respond(e, feed, authorize, member=bound)

# schedule_comment_adopt takes in the bytes of the files a comment from a
# subscriber's server carried (event_comment_add), from that server, as the
# feed's own: each that cannot be pulled now stays remote, pulled on first
# serve.
def schedule_comment_adopt(e):
	if e.source != "schedule":
		return
	comment_id = e.data.get("comment", "")
	comment = mochi.db.row("select id, feed from comments where id=?", comment_id) if type(comment_id) == "string" and comment_id else None
	if not comment or not owned(comment["feed"]):
		return
	ids = e.data.get("attachments")
	if not listlike(ids):
		return
	for id in list(ids)[:attachment_adopt_maximum]:
		row = attachment_row(id) if attachment_identifier(id) else None
		# Only the comment's own: the step's data names them, its rows bind them.
		if row and row["object"] == comment_id and row.get("kind") == "comment":
			attachment_adopt(id, comment["feed"], 0)

# Handle comment add request (stream-based request/response)
def event_comment_add(e):
	user_id = e.user.identity.id if e.user and e.user.identity else None
	feed_id = e.header("to")
	commenter_id = e.header("from")

	# Get feed data
	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		e.stream.write({"error": "errors.feed_not_found"})
		return

	# The same comment sent again by its commenter, the first answer lost, is
	# answered as the first was before anything else is asked of it, so a
	# refusal always means this feed holds none of it: the commenter's server
	# then unwinds what it kept (comment_make).
	input_id = e.content("id")
	if input_id and not mochi.text.valid(input_id, "id"):
		e.stream.write({"error": "errors.invalid_comment_id"})
		return
	if input_id:
		race_once("races/comment", input_id, "early")
	if input_id and mochi.db.exists("select 1 from comments where id=? and feed=? and subscriber=?", input_id, feed_id, commenter_id):
		e.stream.write({"id": input_id})
		return

	# Check if commenter has permission to comment
	if not check_event_access(commenter_id, feed_id, "comment"):
		e.stream.write({"error": "errors.not_allowed_comment"})
		return

	# Validate post exists
	post_id = e.content("post")
	if not mochi.db.exists("select id from posts where id=? and feed=?", post_id, feed_id):
		e.stream.write({"error": "errors.post_not_found"})
		return

	# Validate parent if provided. Scope to the feed: an unscoped lookup let a
	# caller pass a parent from another feed and, via the post_id reassignment
	# below, inject a comment into that feed's thread (feed_comments renders by
	# post/parent, not feed).
	parent_id = e.content("parent") or ""
	if parent_id:
		parent = mochi.db.row("select * from comments where id=? and feed=?", parent_id, feed_id)
		if not parent:
			e.stream.write({"error": "errors.parent_not_found"})
			return
		# Ensure we reply to the correct post thread - trust the parent's post ID
		post_id = parent["post"]

	# Validate body
	body = e.content("body")
	if not mochi.text.valid(body, "text"):
		e.stream.write({"error": "errors.invalid_body"})
		return

	# Validate commenter name
	name = e.content("name")
	if not mochi.text.valid(name, "name"):
		e.stream.write({"error": "errors.invalid_name"})
		return

	# Preserve the caller-generated ID when provided so optimistic UI state
	# stays in sync. Only in the shape this server mints (checked above), and
	# only when no post or comment has it: the id keys the comment's
	# attachments and reactions.
	uid = input_id or mochi.uid()
	if identifier_held(uid):
		e.stream.write({"error": "errors.duplicate_id"})
		return

	now = mochi.time.now()

	# The commenter's anchor is a claim; bound to the post's own attachments.
	anchor = comment_anchor(post_id, feed_id, e.content("attachment"))

	# The people the commenter picked as mentioned, checked as the owner's own
	# comments' are; None from a commenter whose client sends none.
	mentions = mention_ids(e.content("mentions"))

	# Store the comment
	mochi.db.execute("insert into comments (id, feed, post, parent, subscriber, name, body, created, attachment, mentions) values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
		uid, feed_id, post_id, parent_id, commenter_id, name, body, now, anchor, mention_stored(mentions))
	mochi.db.commit.fire("comments", "insert", uid)

	# Store the request's attachment metadata, and take the bytes in from the
	# commenter once this has answered (schedule_comment_adopt), so the
	# commenter's server is not kept waiting on every file; a pull that fails
	# heals on serve.
	attachments = e.content("attachments") or []
	if attachments:
		accepted = attachment_store(attachments, commenter_id, uid, kind="comment")  # attachment-ok: the handler checked the commenter's comment access above
		if accepted:
			# "adopt/delay" on a development server holds the step back.
			mochi.schedule.after("schedule_comment_adopt", {"comment": uid, "attachments": accepted[:attachment_adopt_maximum]}, development("adopt/delay", 0))
	# The copies are the commenter's word: the owner forwards only those a
	# copy has confirmed, and tells of the rest as each is (reply_vouch).
	claims = replies_store(uid, e.content("copies"))
	copies = [c for c in claims if reply_claimed(dict(c, comment=uid), {"feed": feed_id, "id": uid})]
	if development("races/note", False) and type(e.content("race")) == "dict":
		reply_confirm(e.content("race"), e.content("racer"))

	set_post_updated(post_id)
	set_feed_updated(feed_id)

	# comment/create WebSocket notification is fired by the commit hook above
	# (see mochi.db.commit.fire / on_db_commit at the top of this file).

	# Raise the owner's own notification here: the fan-out below reaches the
	# owner's copy too, but finds the comment already written and stops.
	notify_comment(feed_id, e.user.identity.id, {"id": uid, "post": post_id, "parent": parent_id,
		"subscriber": commenter_id, "name": name, "body": body, "mentions": mentions})

	# Fan out to the other subscribers through the durable broadcast log, the
	# same event the owner's own comment path emits. Nothing else carries it:
	# the websocket reaches only browsers on this server, and a replica resyncs
	# only when it notices a gap. broadcast_event sends from the feed
	# entity, which this handler's user owns, as event_tag_add_submit does.
	comment_event = {"id": uid, "post": post_id, "parent": parent_id, "created": now,
		"subscriber": commenter_id, "name": name, "body": body, "attachment": anchor}
	if attachments:
		comment_event["attachments"] = attachments
	if copies:
		comment_event["copies"] = copies
	if mentions != None:
		comment_event["mentions"] = mentions
	broadcast_event(feed_id, "comment/create", comment_event, commenter_id)
	# A copy confirmed already that was taken as a comment of its own before
	# the claim came is folded into this one.
	for c in copies:
		reply_fold({"id": uid, "feed": feed_id, "post": post_id, "parent": parent_id}, c["remote"])
	# A copy confirmed after the claims were read and before the comment went
	# out was told ahead of it, to subscribers not yet holding the comment,
	# who let it go: it is told again, now behind the comment.
	# A claim no copy has confirmed is read from its network later, out of
	# this handler.
	told = [c["remote"] for c in copies]
	waiting = []
	for c in claims:
		if not reply_claimed(dict(c, comment=uid), {"feed": feed_id, "id": uid}):
			waiting.append(c)
		elif c["remote"] not in told:
			told.append(c["remote"])
			reply_vouch(feed_id, uid, c["remote"])
	reply_book(uid, commenter_id, waiting)
	if body:
		notify_mentions(feed_id, post_id, body, commenter_id, name, uid, mentions)

	race_once("races/comment", uid, "taken")
	e.stream.write({"id": uid})

# The OpenGraph tags of a feed's page, or of a post's, for link previews.
def opengraph_feed(params):
	# The entity core describes the page for, whose storage this reads: under
	# a route to one feed, "/" and "/<post>" name no feed in their path, and
	# "/<post>" fills the feed parameter with its pattern's own ":feed".
	feed_id = params.get("entity", "") or params.get("feed", "")
	post_id = params.get("post", "")

	# Default values. Resolved via mochi.app.label() so anonymous viewers
	# (crawlers, link previews, etc.) get a localised string per their
	# Accept-Language header — see Phase 1 Wave 4 step 20 in claude/plans/languages.md.
	og = {
		"title": mochi.app.label("opengraph.fallback.title"),
		"description": mochi.app.label("opengraph.fallback.description"),
		"type": "website"
	}

	# Look up feed by ID or fingerprint
	feed = None
	if feed_id:
		feed = mochi.db.row("select * from feeds where id=?", feed_id)
		if not feed:
			feed = mochi.db.row("select * from feeds where fingerprint=?", feed_id)

	if feed:
		# OpenGraph is rendered for anonymous crawlers / link previews in the
		# owner's DB context with no caller identity, so treat every request as
		# untrusted and ask the access rules directly - never the privacy field,
		# which decides directory publication only. A feed that grants "*" view
		# at creation passes; anything else emits no name or post content. A
		# logged-in viewer still gets the real page through the SPA.
		if not check_event_access(None, feed["id"], "view"):
			return og

		og["title"] = feed["name"]
		og["description"] = mochi.app.label("opengraph.feed.description", name=feed["name"])

		# If specific post requested, use post content
		if post_id:
			# Bind the post to the route feed so a post from another feed (e.g. a
			# private or subscribed feed in the owner's DB) can't be named.
			post = mochi.db.row("select * from posts where id=? and feed=?", post_id, feed["id"])
			# A post for followers alone is shown to nobody here: this page
			# is for strangers.
			if post and post.get("visibility", "public") == "followers":
				post = None
			if post:
				og["type"] = "article"
				webmention_page(og, feed, post)
				# Use first 200 chars of post body as description
				body = post["body"]
				if text_codepoints(body) > 200:
					body = text_cut(body, 197) + "..."
				og["description"] = body
				og["title"] = mochi.app.label("opengraph.post.title", name=feed["name"])

				# Check for image attachment
				attachments = attachment_list(post_id)
				for att in attachments:
					if att.get("type", "").startswith("image/"):
						og["image"] = opengraph_image(params, feed, att)
						break
		else:
			# No specific post - check the most recent public post for an
			# image: a followers-only post is not for strangers, nor an
			# unlisted one for a preview.
			recent = mochi.db.row("select id from posts where feed=? and visibility='public' order by created desc limit 1", feed["id"])
			if recent:
				attachments = attachment_list(recent["id"])
				for att in attachments:
					if att.get("type", "").startswith("image/"):
						og["image"] = opengraph_image(params, feed, att)
						break

	return og

def opengraph_image(params, feed, att):
	"""A picture's address for a page's OpenGraph, from the host's root: the
	feed's attachment route under the path feeds answers at on the page's
	host (the base core gives the function, as a.base gives an action). A
	relative address would be joined under the page's own path, which a post's
	page nests beneath the feed's."""
	fingerprint = feed["fingerprint"] if feed.get("fingerprint") else mochi.entity.fingerprint(feed["id"])
	return params["base"] + "/" + fingerprint + "/-/attachments/" + att["id"]

# CROSS-APP PROXY ACTIONS

# Proxy user search to people app
def action_users_search(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	query = a.input("search", "")
	results = mochi.service.call("people", "users/search", query)
	return {"data": {"results": results}}

# Proxy groups list to people app
def action_groups(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	groups = mochi.service.call("friends", "groups/list")
	return {"data": {"groups": groups}}

# SOURCES

# List sources for a feed (owner only)
def action_sources_list(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return

	if not is_feed_owner(user_id, feed):
		a.error.label(403, "errors.access_denied")
		return

	sources = mochi.db.rows("select * from sources where feed=?", feed["id"])
	# A source following a person through a hosted account says how the
	# follow stands (phase 17).
	for source in sources:
		if source["type"] == "person/posts" and source.get("account"):
			source["state"] = source_state(source)
	return {"data": {"sources": sources, "waiting": waiting_servers(feed["id"])}}

# Edit a source (owner only)
def action_sources_edit(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return

	if not is_feed_owner(user_id, feed):
		a.error.label(403, "errors.access_denied")
		return

	source_id = a.input("source")
	source = mochi.db.row("select * from sources where id=? and feed=?", source_id, feed["id"])
	if not source:
		a.error.label(404, "errors.source_not_found")
		return

	name = a.input("name")
	credibility = a.input("credibility")

	if name != None:
		if not mochi.text.valid(name, "line"):
			a.error.label(400, "errors.invalid_name")
			return
		mochi.db.execute("update sources set name=? where id=?", name, source_id)

	if credibility != None:
		if not decimal(credibility):
			a.error.label(400, "errors.credibility_range")
			return
		cred = int(credibility)
		if cred < 0 or cred > 100:
			a.error.label(400, "errors.credibility_range")
			return
		mochi.db.execute("update sources set credibility=? where id=?", cred, source_id)
		post_rows = mochi.db.rows("select post from source_posts where source=?", source_id) or []
		post_ids = [r["post"] for r in post_rows]
		if post_ids:
			for batch in chunks(post_ids, BATCH):
				placeholders = ", ".join(["?" for _ in batch])
				mochi.db.execute("update posts set credibility=? where id in (" + placeholders + ")", cred, *batch)
			# Credibility multiplies the interest score, so rescore the affected posts
			# now; deleting the score rows instead leaves them at 0 until an unrelated
			# rescore.
			score_posts_for_viewer(post_ids, user_id)
			broadcast_event(feed["id"], "post/credibility", {"posts": post_ids, "credibility": cred})
		mochi.db.execute("delete from score_cache where feed=?", feed["id"])

	transform = a.input("transform")
	if transform != None:
		if len(transform) > 2000:
			a.error.label(400, "errors.transform_too_long")
			return
		mochi.db.execute("update sources set transform=? where id=?", transform, source_id)

	return {"data": {"ok": True}}

# Add a source to a feed (owner only)
def action_sources_add(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	feed_id = feed["id"]

	if not is_feed_owner(user_id, feed):
		a.error.label(403, "errors.access_denied")
		return

	source_type = a.input("type")
	url = a.input("url")
	name = a.input("name")

	if source_type == "feed/memories":
		return sources_add_memories(a, feed, name)

	if not source_type or not url:
		a.error.label(400, "errors.type_and_url_required")
		return

	if source_type == "rss":
		return sources_add_rss(a, feed, url, name)
	elif source_type == "feed/posts":
		return sources_add_feed(a, feed, url, name)
	elif source_type in ACCOUNT_SOURCE_TYPES:
		return sources_add_account(a, feed, source_type, url, name)
	elif source_type == "person":
		return sources_add_person(a, feed, url, name)
	elif source_type == "tag":
		return sources_add_tag(a, feed, url, name)
	elif source_type == "bluesky":
		return sources_add_bluesky(a, feed, url, name)
	else:
		a.error.label(400, "errors.invalid_source_type")
		return

# Add an RSS source. A caller that has fetched the document already, to choose
# this address among several, passes its result.
def sources_add_rss(a, feed, url, name, result=None):
	feed_id = feed["id"]

	# Validate URL format
	if not url.startswith("http://") and not url.startswith("https://"):
		a.error.label(400, "errors.url_scheme_required")
		return

	# Check for duplicate URL
	if mochi.db.exists("select 1 from sources where feed=? and url=?", feed_id, url):
		a.error.label(400, "errors.source_exists")
		return

	# Fetch the RSS feed to validate and get initial items
	if result == None:
		result = mochi.rss.fetch(url, {})
	status = result["status"]

	if status == 0:
		a.error.label(502, "errors.unable_to_fetch_feed")
		return
	if status < 200 or status >= 300:
		a.error.label(502, "errors.feed_returned_status", status=status)
		return

	# Use feed title as name if not provided
	if not name:
		name = strip_title(result.get("title", ""))
	if not name:
		name = url

	# AI credibility suggestion
	suggested_credibility = None
	credibility = 100
	link = result.get("link", "")
	domain = ""
	if link:
		# Extract domain from feed link
		parts = link.split("//", 1)
		if len(parts) > 1:
			domain = parts[1].split("/", 1)[0]
	if not domain:
		# Fall back to URL
		parts = url.split("//", 1)
		if len(parts) > 1:
			domain = parts[1].split("/", 1)[0]

	ai_prompt = get_user_ai_prompt(a, "credibility").replace("{{source}}", name).replace("{{domain}}", domain)
	ai_result = mochi.ai.prompt(ai_prompt, account=resolve_ai_account(0))
	if ai_result and ai_result.get("status") == 200:
		ai_text = ai_result.get("text", "").strip()
		if decimal(ai_text):
			score = int(ai_text)
			if score >= 0 and score <= 100:
				credibility = score
				suggested_credibility = score

	source, count = rss_source_create(feed_id, url, name, result, a.user.identity.id if a.user else None, credibility)
	response = {"source": source, "ingested": count}
	if suggested_credibility != None:
		response["suggested_credibility"] = suggested_credibility
	return {"data": response}

# The RSS source row from a fetched document, with the document's items as the
# source's history and its polls booked. Answers (source, ingested).
def rss_source_create(feed_id, url, name, result, user_id, credibility=100):
	source_id = mochi.uid()
	now = mochi.time.now()
	ttl = result.get("ttl", 0)
	etag = result.get("headers", {}).get("etag", "")
	modified = result.get("headers", {}).get("last-modified", "")
	base = 300  # 5 minutes default
	max_interval = 86400  # 24 hours

	mochi.db.execute("insert into sources (id, feed, type, url, name, credibility, base, max, interval, next, jitter, changed, etag, modified, ttl, fetched) values (?, ?, 'rss', ?, ?, ?, ?, ?, ?, ?, 60, ?, ?, ?, ?, ?)",
		source_id, feed_id, url, name, credibility, base, max_interval, base, now + base + 60, now, etag, modified, ttl, now)

	# Ingest initial items. notify=False: this backfills the source's
	# history for a user who is adding the source right now - it isn't news.
	items = result.get("items", [])
	count, _ = ingest_rss_items(source_id, feed_id, items, user_id, notify=False)

	# Schedule next poll
	mochi.schedule.after("schedule_sources_poll", {"feed": feed_id}, base)

	# Ensure daily watchdog is running
	ensure_sources_watchdog()

	source = mochi.db.row("select * from sources where id=?", source_id)
	websub_follow(source, result)
	return (source, count)

# Add a Mochi feed source
def sources_add_feed(a, feed, source_feed_id, name):
	feed_id = feed["id"]

	if not mochi.text.valid(source_feed_id, "entity") and not mochi.text.valid(source_feed_id, "fingerprint"):
		a.error.label(400, "errors.invalid_feed_id")
		return

	# Resolve fingerprint to entity ID
	resolved_id = resolve_feed_id(source_feed_id)
	if not resolved_id:
		a.error.label(404, "errors.source_feed_not_found")
		return

	# Can't add self as source
	if resolved_id == feed_id:
		a.error.label(400, "errors.cannot_add_own_feed")
		return

	# Check for duplicate
	if mochi.db.exists("select 1 from sources where feed=? and url=?", feed_id, resolved_id):
		a.error.label(400, "errors.source_exists")
		return

	# Subscribe to the source feed via the existing mechanism
	server = a.input("server")

	# Get feed info from directory if no server
	schema = None
	peer = None
	feed_name = name
	if server:
		peer = mochi.remote.peer(server)
		if not peer:
			a.error.label(502, "errors.unable_to_connect")
			return
		response = mochi.remote.request(resolved_id, "feeds", "info", {"feed": resolved_id}, peer)
		if response.get("error"):
			remote_error(a, response, 404)
			return
		if not feed_name:
			feed_name = remote_name(response.get("name"), resolved_id)
	else:
		directory = mochi.directory.get(resolved_id)
		if directory and len(directory) > 0:
			if not feed_name:
				feed_name = remote_name(directory.get("name"), resolved_id)
			server = directory.get("location", "")
			if server:
				peer = mochi.remote.peer(server)

	# For local feeds, look up the name from our database
	if not feed_name:
		local_feed = mochi.db.row("select name from feeds where id=?", resolved_id)
		if local_feed:
			feed_name = local_feed["name"]

	if not feed_name:
		feed_name = resolved_id

	# Create feed entry if it doesn't exist locally (source subscriptions tracked in sources table)
	fp = mochi.entity.fingerprint(resolved_id) or ""
	# populated=0 until a schema arrives and is stored, as in action_subscribe.
	mochi.db.execute("insert or ignore into feeds (id, name, subscribers, updated, server, fingerprint, populated) values (?, ?, 0, ?, ?, ?, 0)",
		resolved_id, feed_name, mochi.time.now(), server or "", fp)

	# The schema, asked for as a subscriber, held from a resync until its pull
	# is stored, and taken a first part here, as action_subscribe asks for it.
	# The posts its continuation brings are copied in when it completes
	# (feed_completed).
	mochi.db.execute("update feeds set synced=? where id=?", mochi.time.now(), resolved_id)
	if peer:
		schema = schema_fetch(resolved_id, peer, SCHEMA_START, a.user.identity.name)
	if schema_arrived(schema):
		if insert_feed_schema(resolved_id, schema, peer, None, 0, 0, pull_subscribed(resolved_id)):
			feed_completed(resolved_id)
	else:
		mochi.db.execute("update feeds set synced=0 where id=?", resolved_id)

	# Send P2P subscribe message
	user_id = a.user.identity.id
	registration_send(server or "", headers(user_id, resolved_id, "subscribe"), {"name": a.user.identity.name})
	mochi.broadcast.touch(resolved_id)

	# Create source record. One whose feed is still filling is not yet
	# fetched: the rest of the feed's history is copied in once its pull
	# completes (feed_completed).
	source_id = mochi.uid()
	now = mochi.time.now()
	filling = mochi.db.exists("select 1 from feeds where id=? and populated=0", resolved_id)
	mochi.db.execute("insert into sources (id, feed, type, url, name, fetched) values (?, ?, 'feed/posts', ?, ?, ?)",
		source_id, feed_id, resolved_id, feed_name, 0 if filling else now)

	# Copy existing posts from source feed into aggregating feed
	count = ingest_feed_posts(source_id, feed_id, resolved_id)

	source = mochi.db.row("select * from sources where id=?", source_id)
	return {"data": {"source": source, "ingested": count}}

# Add a memories source (one per feed)
def sources_add_memories(a, feed, name):
	feed_id = feed["id"]

	# Only one memories source per feed
	if mochi.db.exists("select 1 from sources where feed=? and type='feed/memories'", feed_id):
		a.error.label(400, "errors.memories_source_exists")
		return

	if not name:
		name = mochi.app.label("source.memories.name")

	source_id = mochi.uid()
	mochi.db.execute("insert into sources (id, feed, type, url, name, base, max, interval, next, jitter, fetched) values (?, ?, 'feed/memories', '', ?, 0, 0, 0, 0, 0, 0)",
		source_id, feed_id, name)

	source = mochi.db.row("select * from sources where id=?", source_id)
	return {"data": {"source": source, "ingested": 0}}

# Remove a source from a feed (owner only)
def action_sources_remove(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	feed_id = feed["id"]

	if not is_feed_owner(user_id, feed):
		a.error.label(403, "errors.access_denied")
		return

	source_id = a.input("source")
	if not source_id:
		a.error.label(400, "errors.source_id_required")
		return

	source = mochi.db.row("select * from sources where id=? and feed=?", source_id, feed_id)
	if not source:
		a.error.label(404, "errors.source_not_found")
		return

	delete_posts = a.input("delete_posts") == "true"
	mochi.log.debug("sources_remove: source=%s delete_posts=%v raw=%v", source_id, delete_posts, a.input("delete_posts"))
	source_remove(feed, source, user_id, delete_posts)
	return {"data": {"success": True}}

# source_remove takes a source off a feed, with the posts it brought where
# asked; a person followed through a hosted account is unfollowed unless
# another feed still follows them through it, or the follow is already gone,
# as when a Bluesky app deleted its record.
def source_remove(feed, source, user_id, delete_posts, unfollow=True):
	feed_id = feed["id"]
	source_id = source["id"]

	# Delete posts before source_posts so the subqueries can find them. Bulk row
	# deletes, not a per-post loop, which timed out on a large source; attachment
	# files have no bulk clear, so those go per post.
	if delete_posts:
		post_ids = mochi.db.rows("select post from source_posts where source=?", source_id)
		mochi.log.debug("sources_remove: found %v posts to delete", len(post_ids))
		for row in post_ids:
			attachment_clear(row["post"])  # attachment-ok: posts of a source the feed's owner removes (callers act for the owner)
		for row in mochi.db.rows("select id from comments where post in (select post from source_posts where source=?)", source_id) or []:
			attachment_clear(row["id"], kind="comment")  # attachment-ok: as above
		mochi.db.execute("delete from tags where object in (select post from source_posts where source=?)", source_id)
		mochi.db.execute("delete from reactions where post in (select post from source_posts where source=?)", source_id)
		mochi.db.execute("delete from boosts where post in (select post from source_posts where source=?)", source_id)
		mochi.db.execute("delete from replies where comment in (select id from comments where post in (select post from source_posts where source=?))", source_id)
		mochi.db.execute("delete from confirmations where comment in (select id from comments where post in (select post from source_posts where source=?))", source_id)
		mochi.db.execute("delete from comments where post in (select post from source_posts where source=?)", source_id)
		mochi.db.execute("delete from posts where id in (select post from source_posts where source=?)", source_id)
		mochi.db.execute("delete from follows where post in (select post from source_posts where source=?)", source_id)

	# Posts from another network that earlier versions published on lose
	# their copies whether or not the posts stay. A kept post is about to
	# lose its link to the source, so those copies are detached from it, as a
	# deleted post's are, to be found and withdrawn with those. A boost the
	# user chose is not one of them (see copies_stray).
	network = source["type"] in NETWORK_SOURCE_TYPES
	if network and not delete_posts:
		mochi.db.execute("update copies set post='-'||post where account!='' and post in (select sp.post from source_posts sp join published d on d.feed=? and d.remote=sp.guid where sp.source=?)", feed_id, source_id)

	# Delete source_posts (FK references both sources and posts), then the source
	mochi.db.execute("delete from source_posts where source=?", source_id)
	mochi.db.execute("delete from sources where id=?", source_id)

	# The copies are withdrawn in scheduled batches: one request each would
	# outlast this one on a large source.
	if delete_posts or network:
		copies_withdraw_start()
	source_leave(feed_id, source, user_id, unfollow)

# source_leave is what a source gone from a feed ends outside it, its row
# already deleted: its WebSub subscription; the follow of a person followed
# through a hosted account, unless another feed still follows them through it;
# another Mochi feed it read, let go of where nothing else reads it; and the
# feed's polls, once no polled source is left. A feed deleted whole takes each
# of its sources off this way, or their servers deliver to it for ever.
def source_leave(feed_id, source, user_id, unfollow=True):
	source_id = source["id"]
	if web_protocols():
		mochi.websub.unsubscribe(source_id)

	# A person followed through a hosted account is unfollowed, unless another
	# feed still follows them through it (phases 17 and 19), or the follow has
	# already ended, refused or dropped on their side, which the account no
	# longer lists and would refuse to undo.
	if unfollow and source["type"] == "person/posts" and source.get("account"):
		acc = publish_account(source["account"])
		if acc and acc.get("hosted") and not person_followed_elsewhere(acc, source["url"], source_id) and mochi.account.following(acc["id"], actor=source["url"]):
			mochi.account.unfollow(acc["id"], source["url"])

	# For feed/posts type, clean up feed data if no longer needed
	if source["type"] == "feed/posts":
		source_feed_id = source["url"]
		# Only delete feed data if no other sources reference it and no user is
		# subscribed, and never a feed of this user's own that was the source
		has_other_source = mochi.db.exists("select 1 from sources where type='feed/posts' and url=?", source_feed_id)
		has_subscriber = mochi.db.exists("select 1 from subscribers where feed=?", source_feed_id)
		if not has_other_source and not has_subscriber and not owned(source_feed_id):
			source_feed = mochi.db.row("select server from feeds where id=?", source_feed_id)
			registration_send(source_feed["server"] if source_feed else "", headers(user_id, source_feed_id, "unsubscribe"), {})
			feed_drop(source_feed_id)

	# Cancel scheduled polls only if no polled sources remain on this feed
	if not mochi.db.exists("select 1 from sources where feed=? and " + POLLED_SQL, feed_id):
		scheduled = mochi.schedule.list()
		for se in scheduled:
			if se.event == "schedule_sources_poll" and se.data.get("feed") == feed_id:
				se.cancel()


# rss_listed reports whether a source already holds an item listed again
# under another fragment of its guid: a post whose guid is the same before "#"
# (or is that part alone, as guids were stored before fragments were kept),
# whose item had the same link, and the same title or the same description.
# BBC News lists an article again with its description, and sometimes a new
# title; a changelog's entries share the page's link but not their words.
def rss_listed(source_id, page, link, title, html):
	rows = mochi.db.rows("select p.data from source_posts sp join posts p on p.id=sp.post where sp.source=? and (sp.guid=? or (sp.guid>=? and sp.guid<?))", source_id, page, page + "#", page + "$")
	for row in rows:
		data = json.decode(row["data"] or "{}", None)
		rss = data.get("rss") if type(data) == "dict" else None
		if type(rss) != "dict":
			continue
		item = rss.get("origin") if type(rss.get("origin")) == "dict" else rss
		if item.get("link") == link and ((title and item.get("title") == title) or item.get("html") == html):
			return True
	return False

# Ingest RSS items into posts and source_posts tables
# Store the new items of one fetch as posts. Returns (new posts, complete);
# complete is False when the deadline passed with items still unread.
def ingest_rss_items(source_id, feed_id, items, user_id=None, notify=True, deadline=None):
	count = 0
	new_posts = []
	complete = True
	now = mochi.time.now()
	feed_row = mochi.db.row("select ai_mode, ai_account from feeds where id=?", feed_id)
	ai_mode = feed_row["ai_mode"] if feed_row else ""
	source_row = mochi.db.row("select type, name, url, transform, credibility from sources where id=?", source_id)
	seen_guids = {}

	# Whether a post's categories wait to become tags (schedule_rss_tags).
	tagging = False

	# Whether a post's article image waits to be looked up
	# (schedule_rss_images).
	imaging = False

	for item in items:
		# The budget is checked between items, not only between sources, so
		# one large batch never outlasts the compute limit. Stop here and
		# leave the rest to the follow-up run.
		if deadline != None and mochi.time.now() >= deadline:
			complete = False
			break
		guid = item.get("guid", "")
		if not guid:
			guid = item.get("link", "")
		if not guid:
			continue

		# Skip duplicates, within this batch and in the database. An item is
		# known by its whole guid, and is also the same item as one whose
		# guid differs only after "#" when its link and words are the same
		# (rss_listed): BBC News lists one article under "#1" and "#8", while
		# a page of notes gives each note its own fragment.
		if guid in seen_guids:
			continue
		seen_guids[guid] = True
		if mochi.db.exists("select 1 from source_posts where source=? and guid=?", source_id, guid):
			continue
		title = strip_title(item.get("title", ""))
		description_html = item.get("description", "")
		origin = {"link": safe_link(item.get("link", "")), "title": title, "html": description_html}
		if origin["link"] and rss_listed(source_id, guid.split("#")[0], origin["link"], title, description_html):
			continue

		# Format post body - strip HTML from description
		description = strip_html(description_html)
		# RSS <link> is third-party; keep only http(s) so it never renders as a
		# javascript: href downstream.
		link = safe_link(item.get("link", ""))
		parts = []
		if title:
			parts.append(title)
		if description:
			parts.append(description)
		if link:
			parts.append(link)
		body = "\n\n".join(parts)
		if not body:
			continue

		# An item whose description is only an image (xkcd, SMBC) carries its words in
		# the image's title/alt, which strip_html drops; pass that text so the
		# transform can use it.
		t_input = {"title": title, "description": description, "link": link}
		if not description:
			image_text = image_alt_text(description_html)
			if image_text:
				t_input["image_text"] = image_text
		t_action, t_fields = transform_post(source_row["transform"] if source_row else "", feed_id, t_input)
		if t_action == "drop":
			continue
		transformed = t_fields.get("title") != title or t_fields.get("description") != description or t_fields.get("link") != link
		if transformed:
			title = t_fields.get("title", title)
			description = t_fields.get("description", description)
			t_link = safe_link(t_fields.get("link", link))
			t_parts = []
			if title:
				t_parts.append(title)
			if description:
				t_parts.append(description)
			if t_link:
				t_parts.append(t_link)
			body = "\n\n".join(t_parts)
			description_html = ""
			# The link is navigation, not content: a transform that returns it
			# empty or unsafe would leave the post with no pointer to its
			# article, so the stored post keeps the item's own link.
			link = t_link or link

		# Store structured RSS data for rich rendering. The feed's own image is
		# often a tiny thumbnail, and many items carry none, so the article's
		# og:image is looked up once the item is stored (schedule_rss_images),
		# at the pace the app's fetches share, and sent on: viewing a post
		# never fetches, and neither adding a source nor a poll waits on it.
		image = safe_link(item.get("image", ""))
		rss_data = {"title": title, "link": link, "html": description_html}
		# The item as the feed gave it, kept where a transform changed it,
		# for rss_listed to know the item when it is listed again.
		if transformed:
			rss_data["origin"] = origin
		if image:
			rss_data["image"] = image
		if source_row and source_row["name"]:
			rss_data["source"] = source_row["name"]
		data = json.encode({"rss": rss_data})
		post_format = "markdown" if transformed else "text"

		# Use published timestamp or now
		created = item.get("published", 0)
		if not created or created <= 0:
			created = now

		body = printable(body)
		post_id = mochi.uid()
		mmdd = compute_mmdd(created)
		source_credibility = source_row["credibility"] if source_row else 100
		mochi.db.execute("insert into posts (id, feed, body, data, format, created, updated, mmdd, credibility) values (?, ?, ?, ?, ?, ?, ?, ?, ?)",
			post_id, feed_id, body, data, post_format, created, created, mmdd, source_credibility)
		mochi.db.execute("insert into source_posts (source, post, guid) values (?, ?, ?) on conflict do nothing",
			source_id, post_id, guid)
		winner = mochi.db.row("select post from source_posts where source=? and guid=?", source_id, guid)
		if not winner or winner["post"] != post_id:
			mochi.log.debug("ingest_rss_items: lost race on (source, guid); cleaning up orphan post source=" + source_id + " guid=" + guid)
			mochi.db.execute("delete from posts where id=?", post_id)
			mochi.db.execute("delete from follows where post=?", post_id)
			continue

		# Build post event for P2P broadcast
		post_event = {"id": post_id, "created": created, "body": body, "data": {"rss": rss_data}, "credibility": source_credibility}

		# The item's categories become tags once each is resolved to its
		# Wikidata entity, which core does at one lookup a second: a scheduled
		# step does it, so neither adding a source nor a poll waits on it.
		labels = categories_valid(item.get("categories", []))
		if labels:
			mochi.db.execute("insert or ignore into categories (post, feed, labels, ai) values (?, ?, ?, ?)",
				post_id, feed_id, json.encode(labels), 1 if ai_mode in ("tag", "tag+deduplicate") else 0)
			tagging = True
		if link:
			mochi.db.execute("insert or ignore into images (post, feed, link, created) values (?, ?, ?, ?)", post_id, feed_id, link, now)
			imaging = True

		# On to the feed's accounts, with the source's name and link; the
		# backfill when a source is added is not news and does not go out.
		# A hashtag source is posts on another network, read as a web feed,
		# and never goes out (decision 30).
		if notify and source_row and source_row["type"] == "rss":
			copies = publish_sourced(feed_id, post_id, body, post_format, {"remote": guid, "name": rss_data.get("source", ""), "link": link, "network": "rss", "created": created, "transformed": transformed})
			if copies:
				post_event["copies"] = copies

		if ai_mode in ("tag", "tag+deduplicate"):
			# Defer broadcast until after AI tagging so subscribers see tagged
			# posts; a post with categories goes on to it once they are tags.
			if not labels:
				mochi.schedule.after("schedule_ai_tag", {"feed": feed_id, "post": post_id, "broadcast": True}, 0)
		else:
			broadcast_event(feed_id, "post/create", post_event, user_id)

		count = count + 1
		new_posts.append({"id": post_id, "created": created})

	if tagging:
		categories_book([feed_id], 0)
	if imaging:
		images_book(feed_id, 0)

	if count > 0:
		set_feed_updated(feed_id)
		# Skip owner websocket when AI tagging is pending — schedule_ai_tag sends it after tagging
		if not ai_mode:
			broadcast_websocket(feed_id, {"type": "post/create", "feed": feed_id})

		# Interest scores are computed lazily at view time (action_view); precomputing
		# here would write thousands of rows per pull that most sorts never read.

		# One notification per new post, so the notifications app's roll-up counts
		# posts since the owner last read or cleared it; counting the whole unread
		# backlog re-announced old posts every poll. notify=False for a new source's
		# initial backfill.
		if notify and notification_settings(feed_id)["post"]:
			feed_data = mochi.db.row("select name, fingerprint, read from feeds where id = ?", feed_id)
			if feed_data:
				feed_read = feed_data.get("read", 0)
				feed_name = feed_data.get("name", mochi.app.label("feed.name.fallback"))
				fingerprint = feed_data.get("fingerprint", "")
				for p in new_posts:
					# Posts dated before the feed's mark-all-read are already
					# "caught up" - an RSS feed re-serving old items isn't news.
					if p["created"] > feed_read:
						send_notification(feed_id, "post", feed_name, mochi.app.label("notifications.body.new_posts", count=1), p["id"], "/feeds/" + fingerprint)

	return (count, complete)

# How long one run of schedule_rss_tags may spend resolving categories, in
# seconds: at one lookup a second, well inside the compute limit.
CATEGORY_BUDGET = 40

# How many of a feed's waiting posts one run of schedule_rss_tags reads; the
# budget bounds its time, this the rows it holds.
CATEGORY_POSTS = 100

# How many of an item's categories become tags, as AI tagging finds at most
# ten: each is a Wikidata lookup, at the one a second the whole server shares.
CATEGORY_LABELS = 10

# categories_valid is the tags an item's categories make: valid, distinct,
# and no more than CATEGORY_LABELS of them.
def categories_valid(categories):
	labels = []
	if not listlike(categories):
		return labels
	for category in categories:
		label = validate_tag(str(category))
		if label and label not in labels:
			labels.append(label)
			if len(labels) >= CATEGORY_LABELS:
				break
	return labels

# How long after a run of schedule_rss_tags begins the one booked behind it
# takes over, in seconds: past the run's budget and a lookup that overran it.
CATEGORY_LEASE = 120

# categories_waiting is the feeds with a run of schedule_rss_tags waiting. A run
# under way is not listed, but the one it books behind itself is.
def categories_waiting():
	waiting = {}
	for se in mochi.schedule.list():
		if se.event == "schedule_rss_tags":
			waiting[se.data.get("feed", "")] = True
	return waiting

# categories_book books a run of schedule_rss_tags for each of feeds that has
# none waiting, so a feed's runs follow one another: each holds one of the
# server's schedule slots while it waits its turn at the lookups.
def categories_book(feeds, delay):
	waiting = categories_waiting()
	for feed_id in feeds:
		if feed_id not in waiting:
			mochi.schedule.after("schedule_rss_tags", {"feed": feed_id}, delay)
			waiting[feed_id] = True

# How long after Wikidata did not answer a lookup the next one is tried, in
# seconds: as long as its shortest backoff.
WIKIDATA_RETRY = 60

# How long what waits on Wikidata waits for it to answer, in seconds, from the
# first lookup it did not answer. Past that a label it still does not answer
# is given up as one with no match.
WIKIDATA_PATIENCE = 86400

# wikidata_wait is how long a step waiting on Wikidata since a time waits
# before it asks again: as long as Wikidata has been out, from a minute up to
# an hour, so a long outage is not asked about every minute.
def wikidata_wait(since):
	return min(max(WIKIDATA_RETRY, mochi.time.now() - since), 3600)

# categories_keep puts back the labels of a post's categories not yet looked
# up, behind every other post's. since is when Wikidata first did not answer
# for them, or 0. The post's row is replaced in one statement, so it is never
# out of the table: a new row, and with it a place at the end.
def categories_keep(post_id, feed_id, labels, ai, since):
	value = {"labels": labels, "since": since} if since else labels
	mochi.db.execute("insert or replace into categories (post, feed, labels, ai) values (?, ?, ?, ?)",
		post_id, feed_id, json.encode(value), ai)

# categories_release lets every post of a feed held back for its categories
# go on to AI tagging and its sending, once Wikidata does not answer: their
# tags follow when they are made. A post is booked before it is released, so
# one that dies between the two is tagged twice rather than never sent.
def categories_release(feed_id):
	for row in mochi.db.rows("select post from categories where feed=? and ai=1", feed_id) or []:
		mochi.schedule.after("schedule_ai_tag", {"feed": feed_id, "post": row["post"], "broadcast": True}, 0)
		mochi.db.execute("update categories set ai=0 where post=? and ai=1", row["post"])

# How many article images one run of schedule_rss_images looks up, for how
# many seconds at most, and how long the next run of the feed waits: each is
# a fetch of up to ten seconds, out of the hundred a minute the app's fetches
# share, the sources' own included.
IMAGE_COUNT = 5
IMAGE_BUDGET = 30
IMAGE_PACE = 60

# How long, in seconds, a run of schedule_rss_images may take before the run
# booked behind it takes over: past the compute limit.
IMAGE_LEASE = 400

# images_waiting -> the feeds a run of schedule_rss_images is booked for.
def images_waiting():
	waiting = {}
	for se in mochi.schedule.list():
		if se.event == "schedule_rss_images":
			waiting[se.data.get("feed", "")] = True
	return waiting

# images_book books a run of schedule_rss_images for the feed where none
# waits, so a feed's runs follow one another.
def images_book(feed_id, delay):
	if feed_id not in images_waiting():
		mochi.schedule.after("schedule_rss_images", {"feed": feed_id}, delay)

# schedule_rss_images looks up the article image of the posts a web feed
# brought (images, booked by ingest_rss_items), a few a run, oldest first,
# and keeps the one found in the post's data, telling the subscribers
# (post/image) and the owner's pages. Each post is tried once: its row goes
# before the lookup, so a page whose fetch ends the run is not fetched for
# ever. The run books its follower first, which takes what is left at the
# pace the fetches share, or over from a run that died.
def schedule_rss_images(e):
	if e.source != "schedule":
		return
	feed_id = e.data.get("feed", "")
	if type(feed_id) != "string" or not feed_id:
		return
	if feed_id in images_waiting():
		return
	if not mochi.db.exists("select 1 from images where feed=?", feed_id):
		return
	follower = mochi.schedule.after("schedule_rss_images", {"feed": feed_id}, development("images/lease", IMAGE_LEASE))
	deadline = mochi.time.now() + IMAGE_BUDGET
	for row in mochi.db.rows("select post, link from images where feed=? order by created, rowid limit ?", feed_id, development("images/count", IMAGE_COUNT)) or []:
		if mochi.time.now() >= deadline:
			break
		mochi.db.execute("delete from images where post=?", row["post"])
		post = mochi.db.row("select data from posts where id=? and feed=?", row["post"], feed_id)
		if not post:
			continue
		image = rss_preview(row["link"])
		if not image:
			continue
		data = json.decode(post["data"] or "{}", None)
		if type(data) != "dict" or type(data.get("rss")) != "dict" or data["rss"].get("image") == image:
			continue
		data["rss"]["image"] = image
		mochi.db.execute("update posts set data=? where id=?", json.encode(data), row["post"])
		broadcast_event(feed_id, "post/image", {"post": row["post"], "image": image})
		broadcast_websocket(feed_id, {"type": "post/edit", "feed": feed_id, "post": row["post"]})
	mochi.schedule.cancel(follower.id)
	if mochi.db.exists("select 1 from images where feed=?", feed_id):
		images_book(feed_id, development("images/pace", IMAGE_PACE))

# The article image of a web feed's post the owner looked up once the post
# had gone out (schedule_rss_images).
def event_post_image(e):
	feed_data = feed_by_id(e.user.identity.id, e.header("from"))
	if not feed_data:
		return
	post_id = e.content("post")
	image = e.content("image")
	if type(post_id) != "string" or type(image) != "string" or len(image) > 2000 or safe_link(image) != image or not image:
		return
	post = mochi.db.row("select data from posts where id=? and feed=?", post_id, feed_data["id"])
	if not post:
		return
	data = json.decode(post["data"] or "{}", None)
	if type(data) != "dict" or type(data.get("rss")) != "dict":
		return
	data["rss"]["image"] = image
	mochi.db.execute("update posts set data=? where id=?", json.encode(data), post_id)
	mochi.db.commit.fire("posts", "update", post_id)

# rss_preview is an item's article's og:image, or "" where there is none, the
# app may not reach its host, or the fetch fails.
def rss_preview(link):
	if not link or not link_reachable(link):
		return ""
	return safe_link(mochi.url.preview(link))

def schedule_rss_tags(e):
	"""Make tags of the categories of the posts a web feed brought, each
	resolved to its Wikidata entity, within a budget, leaving what is left to
	the next run. A post leaves the categories table only once it is carried
	forward, so a run that dies part way leaves it to the lease run; a feed's
	runs are one at a time, so two never both make its tags. The
	subscribers are sent the new tags as one batch and the owner's pages each
	one; a post that came while the feed tagged with AI goes on to that
	instead, which sends the post with every tag."""
	if e.source != "schedule":
		return
	feed_id = e.data.get("feed", "")
	if not feed_id:
		return
	# A run booked before the categories table carries its posts in its own
	# data, and they are in no table: put them in this one.
	posts = e.data.get("posts")
	if listlike(posts):
		ai = 1 if e.data.get("ai") else 0
		for entry in posts:
			if type(entry) != "dict":
				continue
			post_id = str(entry.get("post", "") or "")
			labels = categories_valid(entry.get("labels"))
			if post_id and labels:
				mochi.db.execute("insert or ignore into categories (post, feed, labels, ai) values (?, ?, ?, ?)",
					post_id, feed_id, json.encode(labels), ai)
	# One run at a time: another waiting takes these posts, be it one booked
	# for them or the one a run under way has booked behind itself.
	if feed_id in categories_waiting():
		return
	# Booked ahead of the work, so that others see this run, and a run that
	# dies part way is followed by one that takes what it left.
	lease = mochi.schedule.after("schedule_rss_tags", {"feed": feed_id}, CATEGORY_LEASE)
	deadline = mochi.time.now() + CATEGORY_BUDGET
	updates = []
	# When Wikidata first did not answer for the post this run stopped at.
	unanswered = 0
	for row in mochi.db.rows("select post, labels, ai from categories where feed=? order by rowid limit ?", feed_id, CATEGORY_POSTS) or []:
		if mochi.time.now() >= deadline:
			break
		post_id = row["post"]
		# The row stays until the post is carried forward (its rest put back,
		# its AI tagging booked) and goes only then: a run that dies on the
		# way leaves it for the lease run, which looks its labels up again and
		# skips the tags already made. Runs for a feed are one at a time
		# (categories_waiting), so no other run takes it meanwhile.
		if not mochi.db.exists("select 1 from posts where id=? and feed=?", post_id, feed_id):
			mochi.db.execute("delete from categories where post=?", post_id)
			continue
		decoded = json.decode(row["labels"], None)
		since = 0
		if type(decoded) == "dict":
			since = decoded.get("since", 0)
			if type(since) != "int":
				since = 0
			decoded = decoded.get("labels")
		labels = [str(l) for l in decoded] if listlike(decoded) else []
		patient = not since or mochi.time.now() - since < WIKIDATA_PATIENCE
		# The labels Wikidata did not answer for, and those the budget left.
		kept = []
		rest = []
		for index, label in enumerate(labels):
			if mochi.time.now() >= deadline:
				rest = labels[index:]
				break
			results = qid_search(label, "en")
			if results == None and patient:
				# Only this label waits: Wikidata may yet answer for the others.
				kept.append(label)
				continue
			if not results:
				continue
			qid = results[0]["qid"]
			# One tag per entity: another label for the same one is skipped.
			# One a run that died left made and unsent goes in this run's
			# batch, which a subscriber takes once however often it comes.
			made = mochi.db.row("select id, label from tags where object=? and qid=?", post_id, qid)
			if made:
				if not row["ai"] and made["id"] not in [u["id"] for u in updates]:
					updates.append({"id": made["id"], "object": post_id, "label": made["label"], "qid": qid, "relevance": 0, "source": "rss"})
				continue
			tag_id = mochi.uid()
			mochi.db.execute("insert or ignore into tags (id, object, label, qid, source) values (?, ?, ?, ?, 'rss')", tag_id, post_id, label, qid)
			if not row["ai"] and mochi.db.exists("select 1 from tags where id=?", tag_id):
				updates.append({"id": tag_id, "object": post_id, "label": label, "qid": qid, "relevance": 0, "source": "rss"})
		if development("races/categories", False) and mochi.cache.age("races/categories/" + post_id) == None:
			mochi.cache.write("races/categories/" + post_id, "1")
			development_raise("races/categories")
		if kept:
			# Wikidata did not answer. The posts held back for their
			# categories, this one among them, go on to AI tagging and their
			# sending now, their tags following when they are made; the rest
			# of the queue waits for a later run.
			unanswered = since or mochi.time.now()
			categories_keep(post_id, feed_id, kept + rest, row["ai"], unanswered)
			categories_release(feed_id)
			break
		if rest:
			categories_keep(post_id, feed_id, rest, row["ai"], since)
			break
		if row["ai"]:
			mochi.schedule.after("schedule_ai_tag", {"feed": feed_id, "post": post_id, "broadcast": True}, 0)
		# Carried forward: only now does the post leave the table.
		mochi.db.execute("delete from categories where post=?", post_id)
	# Cancelled before the table is read: a post stored since by one who saw
	# the run waiting, and booked none, is then in the table.
	mochi.schedule.cancel(lease.id)
	if mochi.db.exists("select 1 from categories where feed=?", feed_id):
		# Asked again as much later as Wikidata has been out, up to an hour.
		categories_book([feed_id], wikidata_wait(unanswered) if unanswered else 5)
	if not updates:
		return
	broadcast_event(feed_id, "tag/add/batch", {"items": updates})
	for u in updates:
		broadcast_websocket(feed_id, {"type": "tag/add", "feed": feed_id, "post": u["object"], "tag": {"id": u["id"], "label": u["label"], "source": "rss", "relevance": 0}})

# Copy existing posts from a source feed into the aggregating feed
def ingest_feed_posts(source_id, feed_id, source_feed_id):
	posts = mochi.db.rows("select * from posts where feed=?", source_feed_id)
	source = mochi.db.row("select id, feed, transform from sources where id=?", source_id)
	if not source:
		return 0
	count = 0
	for p in posts:
		# Skip if this post was already copied into this feed (e.g. from a previous source addition)
		if mochi.db.exists("select 1 from source_posts sp join posts pt on sp.post=pt.id where sp.guid=? and pt.feed=?", p["id"], feed_id):
			continue
		# A followers-only post stays out, and the transform applies, as on
		# every copy (source_copy).
		if source_copy(source, p):
			count = count + 1

	if count > 0:
		set_feed_updated(feed_id)
		broadcast_websocket(feed_id, {"type": "post/create", "feed": feed_id})

	return count

# Poll a single RSS source for new items
# Poll one RSS source. Returns (new posts, complete). complete is False when
# the run's budget ran out part way through the items: the source is then left
# untouched, so the follow-up run refetches the document and takes the rest,
# skipping the items already stored by their guid. deadline None is unbounded,
# for the manual poll.
def poll_rss_source(source, user_id=None, deadline=None):
	source_id = source["id"]
	feed_id = source["feed"]
	url = source["url"]
	now = mochi.time.now()

	# Build conditional request headers
	req_headers = {}
	if source["etag"]:
		req_headers["If-None-Match"] = source["etag"]
	if source["modified"]:
		req_headers["If-Modified-Since"] = source["modified"]

	result = mochi.rss.fetch(url, req_headers)
	status = result["status"]

	# Calculate effective base considering TTL
	effective_base = source["base"]
	if source["ttl"] > 0:
		ttl_seconds = source["ttl"] * 60
		if ttl_seconds > effective_base:
			effective_base = ttl_seconds

	new_interval = source["interval"]
	new_count = 0

	if status == 304:
		# Not modified - back off
		new_interval = min(source["interval"] * 2, source["max"])
	elif status >= 200 and status < 300:
		# Successful fetch
		items = result.get("items", [])
		new_count, complete = ingest_rss_items(source_id, feed_id, items, user_id, deadline=deadline)
		if not complete:
			return (new_count, False)

		# Update cache headers
		new_etag = result.get("headers", {}).get("etag", "")
		new_modified = result.get("headers", {}).get("last-modified", "")
		new_ttl = result.get("ttl", 0)
		mochi.db.execute("update sources set etag=?, modified=?, ttl=? where id=?",
			new_etag, new_modified, new_ttl, source_id)
		websub_follow(source, result)

		if new_count > 0:
			# New items found - reset interval
			new_interval = effective_base
			mochi.db.execute("update sources set changed=? where id=?", now, source_id)
		else:
			# No new items - back off
			new_interval = min(source["interval"] * 2, source["max"])
	else:
		# Error - back off
		new_interval = min(source["interval"] * 2, source["max"])

	# A source its hub pushes is polled at the longest interval, as a safety
	# net for pushes that never came.
	if websub_pushed(source_id):
		new_interval = source["max"]

	# Update source with new interval and next poll time
	jitter = source["jitter"]
	next_poll = now + new_interval + (mochi.time.now() % max(jitter, 1))
	mochi.db.execute("update sources set interval=?, next=?, fetched=? where id=?",
		new_interval, next_poll, now, source_id)

	return (new_count, True)

def action_sources_follow(a):
	"""Follow a followed source's person again where the follow is gone,
	through the source's own account: the answer's state is the follow's."""
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	if not is_feed_owner(a.user.identity.id, feed):
		a.error.label(403, "errors.access_denied")
		return
	source = mochi.db.row("select * from sources where id=? and feed=? and type='person/posts' and account!=''", a.input("source", ""), feed["id"])
	if not source:
		a.error.label(404, "errors.source_not_found")
		return
	acc = publish_account(source["account"])
	if not acc or not acc.get("hosted"):
		a.error.label(404, "errors.account_not_found")
		return
	if not mochi.account.follow(acc["id"], source["url"]):
		a.error.label(502, "errors.follow_not_sent")
		return
	return {"data": {"state": source_state(source)}}

# Manual poll trigger (owner only)
def action_sources_poll(a):
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	user_id = a.user.identity.id

	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	feed_id = feed["id"]

	if not is_feed_owner(user_id, feed):
		a.error.label(403, "errors.access_denied")
		return

	source_id = a.input("source")
	fetched = 0

	if source_id:
		# Check if it's a memories source
		mem_source = mochi.db.row("select * from sources where id=? and feed=? and type='feed/memories'", source_id, feed_id)
		if mem_source:
			check_memories(feed_id, mem_source["id"])
			return {"data": {"fetched": 0}}

		# Poll a specific polled source
		source = mochi.db.row("select * from sources where id=? and feed=? and " + POLLED_SQL, source_id, feed_id)
		if not source:
			a.error.label(404, "errors.source_not_found")
			return
		fetched, _ = poll_source(source)
	else:
		# Poll every polled source of this feed
		sources = mochi.db.rows("select * from sources where feed=? and " + POLLED_SQL, feed_id)
		for source in sources:
			count, _ = poll_source(source)
			fetched = fetched + count

	return {"data": {"fetched": fetched}}

# Seconds of the compute limit a scheduled poll may spend before it stops
# starting new work and leaves the rest to a follow-up run.
POLL_BUDGET = 50

# Seconds a run holds its feed lock. A crashed run never deletes its own, so
# the lock expires by itself, past the compute limit that cancels a runaway
# handler.
POLL_LOCK = 400

# Seconds until the safety-net poll a run books before its work, so a crash
# resumes polling instead of leaving it to the daily watchdog. It must exceed
# POLL_LOCK: a crashed run leaves its lock behind, and a safety net arriving
# while that lock is live exits without booking anything, which silences the
# feed until the watchdog.
POLL_SAFETY = 460

# Scheduled poll handler - runs via mochi.schedule
def schedule_sources_poll(e):
	if e.source != "schedule":
		return

	data = e.data
	feed_id = data.get("feed", "")
	if not feed_id:
		return
	# Acquire feed-level lock so parallel schedules exit early instead of racing.
	now = mochi.time.now()
	lock_token = mochi.uid()
	mochi.db.execute("delete from poll_locks where expires <= ?", now)
	mochi.db.execute("insert into poll_locks (feed, token, expires) values (?, ?, ?) on conflict do nothing",
		feed_id, lock_token, now + development("polls/lock", POLL_LOCK))
	lock = mochi.db.row("select token from poll_locks where feed=?", feed_id)
	if not lock or lock["token"] != lock_token:
		return

	# Schedule safety net before doing any work - if the handler crashes,
	# polling resumes once its lock has expired instead of waiting for the
	# daily watchdog.
	safety = mochi.schedule.after("schedule_sources_poll", {"feed": feed_id}, development("polls/safety", POLL_SAFETY))

	# Poll a bounded batch of due sources so the handler stays under the compute
	# limit even when many sources align on the same poll tick. The count cap
	# alone does not bound the time: each fetch may take the full 30s outbound
	# timeout. Stop starting new fetches, and new items within a fetch, once
	# the budget is spent, leaving room for the one in flight to finish, and
	# come back in 5s for whatever is left. The items' categories become tags
	# afterwards (schedule_rss_tags), at Wikidata's one lookup a second.
	cap = 20
	deadline = now + development("polls/budget", POLL_BUDGET)
	user_id = e.user.identity.id if e.user else None
	sources = mochi.db.rows("select * from sources where feed=? and " + POLLED_SQL + " and next<=? order by next limit ?", feed_id, now, cap)
	polled = 0
	complete = True
	for source in sources:
		_, complete = poll_source(source, user_id, deadline)
		polled = polled + 1
		if mochi.time.now() >= deadline:
			break

	# Replace safety net with an accurate follow-up schedule.
	safety.cancel()
	if not complete or polled < len(sources) or len(sources) >= cap:
		# Budget spent with items or sources left, or the cap was hit and more
		# are due; come back in 5s to continue draining.
		mochi.schedule.after("schedule_sources_poll", {"feed": feed_id}, 5)
	else:
		earliest = mochi.db.row("select min(next) as next from sources where feed=? and " + POLLED_SQL + " and next > ?", feed_id, now)
		if earliest and earliest["next"]:
			delay = earliest["next"] - mochi.time.now()
			if delay < 10:
				delay = 10
			mochi.schedule.after("schedule_sources_poll", {"feed": feed_id}, delay)

	mochi.db.execute("delete from poll_locks where feed=? and token=?", feed_id, lock_token)

# Ensure a poll is scheduled for this feed
def ensure_feed_poll(feed_id):
	if not mochi.db.exists("select 1 from sources where feed=? and " + POLLED_SQL, feed_id):
		return
	scheduled = mochi.schedule.list()
	for se in scheduled:
		if se.event == "schedule_sources_poll" and se.data.get("feed", "") == feed_id:
			return
	feed_poll_schedule(feed_id)

# feed_poll_schedule(feed_id) schedules a feed's next poll, at the earliest
# time any of its polled sources (every type POLLED_SQL names) is due, and
# no sooner than ten seconds from now. The one implementation behind
# ensure_feed_poll and ensure_polls.
def feed_poll_schedule(feed_id):
	earliest = mochi.db.row("select min(next) as next from sources where feed=? and " + POLLED_SQL, feed_id)
	if earliest and earliest["next"]:
		delay = earliest["next"] - mochi.time.now()
		if delay < 10:
			delay = 10
		mochi.schedule.after("schedule_sources_poll", {"feed": feed_id}, delay)

# Ensure the daily watchdog is scheduled
def ensure_sources_watchdog():
	scheduled = mochi.schedule.list()
	for se in scheduled:
		if se.event == "schedule_sources_watchdog":
			return
	mochi.schedule.every("schedule_sources_watchdog", {}, 86400)

# Ensure a poll is scheduled for every feed with polled sources (POLLED_SQL),
# and the daily watchdog with them. One schedule listing covers all of them, so
# the app's class-level info load can afford it: a user with none costs one
# query, and a user whose schedule rows were lost gets them back on the next
# open rather than on a visit to each feed.
def ensure_polls():
	ensure_account_jobs()
	feeds = mochi.db.rows("select distinct feed from sources where " + POLLED_SQL)
	if not feeds:
		return
	polled = {}
	watchdog = False
	for se in mochi.schedule.list():
		if se.event == "schedule_sources_poll":
			feed_id = se.data.get("feed", "")
			if feed_id:
				polled[feed_id] = True
		elif se.event == "schedule_sources_watchdog":
			watchdog = True
	for feed in feeds:
		if feed["feed"] not in polled:
			feed_poll_schedule(feed["feed"])
	if not watchdog:
		mochi.schedule.every("schedule_sources_watchdog", {}, 86400)

# Daily watchdog - re-create any missing poll schedules
def schedule_sources_watchdog(e):
	if e.source != "schedule":
		return
	ensure_polls()
	copies_withdraw_start()
	# Categories whose run was lost, as one that failed part way is.
	categories_book([row["feed"] for row in mochi.db.rows("select distinct feed from categories") or []], 0)

# send_notification tells the user of something in a feed, and stamps the feed
# (notified) so opening All feeds clears it among the feeds told of since.
def send_notification(feed, type, title, body, item, url):
	mochi.db.execute("update feeds set notified=? where id=?", mochi.time.now(), feed)
	mochi.service.call("notifications", "send",
		type, feed, title, body, url, mochi.app.label("notifications.topic." + type.replace("/", ".")),
		event=type + ":" + item)

# The per-feed notification switches and their defaults: "post" is every new
# post, on unless the user turns it off for the feed.
NOTIFICATION_DEFAULTS = {"post": True}

def notification_settings(feed_id):
	settings = dict(NOTIFICATION_DEFAULTS)
	for row in mochi.db.rows("select kind, enabled from notifications where feed=?", feed_id) or []:
		if row["kind"] in settings:
			settings[row["kind"]] = row["enabled"] == 1
	return settings

# The user's notification switches for a feed they hold.
def action_notifications(a):
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	return {"data": notification_settings(feed["id"])}

# Turn one of the user's notification switches for a feed on or off.
def action_notifications_set(a):
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	kind = a.input("kind", "")
	if kind not in NOTIFICATION_DEFAULTS:
		a.error.label(400, "errors.invalid_notification")
		return
	enabled = a.input("enabled", "")
	if enabled in ("1", "true"):
		value = 1
	elif enabled in ("0", "false"):
		value = 0
	else:
		a.error.label(400, "errors.invalid_data")
		return
	mochi.db.execute("replace into notifications ( feed, kind, enabled ) values ( ?, ?, ? )", feed["id"], kind, value)
	return {"data": notification_settings(feed["id"])}

# The link a notification about a post opens.
def post_url(feed_id, post_id):
	return "/feeds" + post_path(feed_id, post_id)

def post_path(feed_id, post_id):
	"""A post's path under the app's own: /<feed>/<post>, the feed's alone
	for no post, and nothing for a feed with no fingerprint."""
	fingerprint = mochi.entity.fingerprint(feed_id)
	if not fingerprint:
		return ""
	return "/" + fingerprint + "/" + post_id if post_id else "/" + fingerprint

# Follow a post in a feed we hold, so every reply and reaction in it notifies.
def follow(feed_id, post_id):
	mochi.db.execute("insert or ignore into follows ( feed, post ) values ( ?, ? )", feed_id, post_id)

def followed(feed_id, post_id):
	return mochi.db.exists("select post from follows where feed=? and post=?", feed_id, post_id)

def action_post_follow(a):
	return follow_set(a, True)

def action_post_unfollow(a):
	return follow_set(a, False)

def follow_set(a, following):
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	post_id = a.input("post", "")
	if not mochi.db.exists("select id from posts where id=? and feed=?", post_id, feed["id"]):
		a.error.label(404, "errors.post_not_found")
		return
	if following:
		follow(feed["id"], post_id)
	else:
		mochi.db.execute("delete from follows where feed=? and post=?", feed["id"], post_id)
	return {"data": {"following": following}}

# mentioned is whether `body` @mentions the local user `me`, a subscriber of
# the feed - the test notify_mentions sends on, so a reply or reaction notice
# need not repeat a mention the user is already told of: by id where the
# writer's ids came (mention_ids), else by the name the feed's roster holds
# for them.
def mentioned(feed_id, me, body, mentions=None):
	row = mochi.db.row("select name from subscribers where feed=? and id=?", feed_id, me)
	if not row:
		return False
	if mentions != None:
		return me in mentions
	return mention_named(body, row["name"])

# notify_comment raises the local user's notification for a comment that has
# just arrived in a feed they hold: "comment/mine" when it answers one of their
# comments or, for the feed's owner, comments on one of their posts;
# "comment/thread" when it is in a post they follow. `me` is the local
# identity; their own comment raises nothing.
def notify_comment(feed_id, me, comment):
	if not me or comment["subscriber"] == me or mentioned(feed_id, me, comment["body"], comment.get("mentions")):
		return
	if comment["parent"]:
		mine = mochi.db.exists("select id from comments where id=? and feed=? and subscriber=?", comment["parent"], feed_id, me)
	else:
		mine = owned(feed_id)
	if mine:
		kind = "comment/mine"
	elif followed(feed_id, comment["post"]):
		kind = "comment/thread"
	else:
		return
	excerpt = text_cut(comment["body"], 50) + "..." if text_codepoints(comment["body"]) > 50 else comment["body"]
	send_notification(feed_id, kind,
		mochi.app.label("notifications.title.new_comment"),
		mochi.app.label("notifications.body.commented", name=comment["name"], excerpt=excerpt),
		comment["id"], post_url(feed_id, comment["post"]))

# notify_reaction is notify_comment for a reaction to a post, or to `comment`
# on it: "reaction/mine" when it is to one of the user's own, "reaction/thread"
# when it is in a post they follow. A removed reaction raises nothing.
def notify_reaction(feed_id, me, post_id, comment, reactor, name, reaction):
	if not me or not reaction or reactor == me:
		return
	if comment:
		mine = mochi.db.exists("select id from comments where id=? and feed=? and subscriber=?", comment, feed_id, me)
		body = "notifications.body.reacted_to_your_comment" if mine else "notifications.body.reacted_to_comment"
	else:
		mine = owned(feed_id)
		body = "notifications.body.reacted_to_your_post" if mine else "notifications.body.reacted_to_post"
	if mine:
		kind = "reaction/mine"
	elif followed(feed_id, post_id):
		kind = "reaction/thread"
	else:
		return
	send_notification(feed_id, kind,
		mochi.app.label("notifications.title.new_reaction"),
		mochi.app.label(body, name=name, reaction=REACTION_EMOJI.get(reaction, reaction)),
		(comment or post_id) + ":" + reactor + ":" + reaction, post_url(feed_id, post_id))

def action_notifications_clear(a):
	"""Clear notifications for a specific feed."""
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return
	user_id = a.user.identity.id
	feed = get_feed(a)
	if feed:
		if not is_feed_owner(user_id, feed) and not is_user_subscribed(user_id, feed["id"]):
			a.error.label(403, "errors.access_denied")
			return
		mochi.db.execute("update feeds set notified=0 where id=?", feed["id"])
		mochi.service.call("notifications", "clear/object", feed["id"])
	return {"data": {"success": True}}

def action_notifications_clear_class(a):
	"""Clear notifications for every feed All feeds lists, as it is opened:
	those told of since they were last cleared, as each clear tells every open
	bell and phone. The stamp is taken before the clear, so a notification
	arriving between the two is cleared too and stamps the feed again."""
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return
	listed = {fid: True for fid in listed_feeds(a.user.identity.id)}
	for row in mochi.db.rows("select id from feeds where notified>0") or []:
		if row["id"] in listed and mochi.db.execute("update feeds set notified=0 where id=? and notified>0", row["id"]) > 0:
			mochi.service.call("notifications", "clear/object", row["id"])
	return {"data": {"success": True}}

def action_sort_set_default(a):
	"""Set the user's default post sort (applied to All feeds and to feeds with no override)."""
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return
	sort = a.input("sort", "")
	if sort not in VALID_SORTS:
		a.error.label(400, "errors.invalid_sort")
		return
	mochi.db.execute("update settings set sort=? where id=1", sort)
	return {"data": {"sort": sort}}

def action_sort_set_feed(a):
	"""Set the post sort for a specific feed (empty string clears the override)."""
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	user_id = a.user.identity.id
	if not is_feed_owner(user_id, feed) and not is_user_subscribed(user_id, feed["id"]):
		a.error.label(403, "errors.access_denied")
		return
	sort = a.input("sort", "")
	if sort not in VALID_SORTS:
		a.error.label(400, "errors.invalid_sort")
		return
	mochi.db.execute("update feeds set sort=? where id=?", sort, feed["id"])
	return {"data": {"sort": sort}}

# RSS

# Escape special XML characters
def escape_xml(s):
	if not s:
		return ""
	s = s.replace("&", "&amp;")
	s = s.replace("<", "&lt;")
	s = s.replace(">", "&gt;")
	s = s.replace('"', "&quot;")
	s = s.replace("'", "&apos;")
	return s

# Get or create an RSS token for an entity+mode combination
def action_rss_token(a):
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return

	entity = a.input("entity")
	mode = a.input("mode")
	if not entity or not mode:
		a.error.label(400, "errors.missing_entity_or_mode")
		return
	if mode != "posts" and mode != "all":
		a.error.label(400, "errors.invalid_mode")
		return

	user_id = a.user.identity.id

	if entity == "*":
		feed_id = "*"
	else:
		feed_data = feed_by_id(user_id, entity)
		if not feed_data:
			a.error.label(404, "errors.feed_not_found")
			return
		feed_id = feed_data["id"]

	# Check existing token
	existing = mochi.db.row("select token from rss where entity=? and mode=?", feed_id, mode)
	if existing:
		return {"data": {"token": existing["token"]}}

	# Create new token, bound to the feed action and this feed alone. A feed
	# URL is shared casually and lives in reader histories and proxy logs, so
	# it must not also authorise the app's other actions.
	if feed_id == "*":
		token = mochi.token.create("rss", ["rss"], 0, "rss", "")
	else:
		# Bound to the fingerprint, not the id: a subscriber's server holds no
		# entity row for a feed it did not create, so the only identifier it
		# can compare is the one in the URL - which is the fingerprint the feed
		# URL is built from. Core accepts either identifier for an entity it
		# does host, so an owner's existing token keeps working.
		token = mochi.token.create("rss", ["rss"], 0, ":feed/rss", feed_data["fingerprint"] if feed_data.get("fingerprint") else mochi.entity.fingerprint(feed_id))
	if not token:
		a.error.label(500, "errors.failed_create_token")
		return

	now = mochi.time.now()
	mochi.db.execute("insert into rss (token, entity, mode, created) values (?, ?, ?, ?)", token, feed_id, mode, now)
	return {"data": {"token": token}}

# Revoke a feed's RSS access: delete the core token(s) and rss row(s) so the RSS
# URL stops working. The next Copy RSS URL mints a fresh token.
def action_rss_token_revoke(a):
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return

	entity = a.input("entity")
	if not entity:
		a.error.label(400, "errors.missing_entity_or_mode")
		return

	if entity == "*":
		feed_id = "*"
	else:
		feed_data = feed_by_id(a.user.identity.id, entity)
		if not feed_data:
			a.error.label(404, "errors.feed_not_found")
			return
		feed_id = feed_data["id"]

	rss_tokens_revoke(feed_id)
	return {"data": {"ok": True}}

# Serve RSS feed for all subscribed feeds
def action_rss_all(a):
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return

	# Look up mode from token
	token = a.input("token")
	mode = "posts"
	if token:
		rss_row = mochi.db.row("select mode from rss where token=? and entity='*'", token)
		if not rss_row:
			# A token that matches no row is refused rather than ignored, so this
			# path and action_rss agree on what an unrecognised token means.
			a.error.label(403, "errors.not_allowed")
			return
		mode = rss_row["mode"]

	topic, hub = rss_topic(token, "/rss")
	if hub:
		a.header("Link", "<" + hub + '>; rel="hub", <' + topic + '>; rel="self"')
	a.header("Content-Type", "application/rss+xml; charset=utf-8")
	a.print(rss_all_document(a.user.identity.id, mode, rss_base(a), topic, hub))

def rss_all_document(user_id, mode, base, topic="", hub=""):
	"""The all-feeds web feed: the public posts of every feed the user
	follows and, in the all mode, their comments, newest first, linked under
	base, the address feeds answers at; naming this server's hub where the
	address is one of its topics (phase 29)."""
	out = [rss_open(topic, hub)]
	out.append('<title>' + escape_xml(mochi.app.label("rss.all.title")) + '</title>\n')
	out.append('<link>' + escape_xml(base) + '</link>\n')
	out.append('<description>' + escape_xml(mochi.app.label("rss.all.description")) + '</description>\n')

	# Build feed name lookup
	feed_names = {}
	all_feeds = mochi.db.rows("select id, name from feeds")
	for f in all_feeds:
		feed_names[f["id"]] = f["name"]

	# Public posts only: a web feed is read by anyone holding its address.
	if mode == "all":
		rows = mochi.db.rows("""
			select 'post' as type, p.id, p.feed, '' as author, p.body, p.created
			from posts p inner join subscribers s on p.feed = s.feed
			where s.id = ? and p.visibility='public'
			union all
			select 'comment' as type, c.id, c.feed, c.name as author, c.body, c.created
			from comments c inner join subscribers s on c.feed = s.feed inner join posts p on p.id = c.post
			where s.id = ? and p.visibility='public'
			order by created desc limit 100
		""", user_id, user_id)
	else:
		rows = mochi.db.rows("""
			select 'post' as type, p.id, p.feed, '' as author, p.body, p.created
			from posts p inner join subscribers s on p.feed = s.feed
			where s.id = ? and p.visibility='public'
			order by p.created desc limit 50
		""", user_id)

	if rows:
		out.append('<lastBuildDate>' + mochi.time.local(rows[0]["created"], "rfc822") + '</lastBuildDate>\n')

	for row in rows:
		item_id = row["id"]
		feed_id = row["feed"]
		feed_fp = mochi.entity.fingerprint(feed_id) if mochi.text.valid(feed_id, "entity") else feed_id
		item_fp = mochi.entity.fingerprint(item_id) if mochi.text.valid(item_id, "entity") else item_id
		feed_name = feed_names.get(feed_id, mochi.app.label("feed.name.fallback"))
		body = row["body"]
		if text_codepoints(body) > 500:
			body = text_cut(body, 500) + "..."

		if row["type"] == "comment":
			title = feed_name + ": " + mochi.app.label("rss.item.comment_by", author=row["author"])
		else:
			title = feed_name

		link = base + "/" + feed_fp + "/" + item_fp

		out.append('<item>\n')
		out.append('<title>' + escape_xml(title) + '</title>\n')
		out.append('<link>' + escape_xml(link) + '</link>\n')
		out.append('<description>' + escape_xml(body) + '</description>\n')
		out.append('<pubDate>' + mochi.time.local(row["created"], "rfc822") + '</pubDate>\n')
		out.append('<guid isPermaLink="false">' + escape_xml(item_id) + '</guid>\n')
		if row["type"] == "post":
			item_tags = mochi.db.rows("select label from tags where object=?", item_id) or []
			for it in item_tags:
				out.append('<category>' + escape_xml(it["label"]) + '</category>\n')
		out.append('</item>\n')

	out.append('</channel>\n')
	out.append('</rss>')
	return "".join(out)

# Serve RSS feed for an entity
def action_rss(a):
	if not a.user:
		a.error.label(401, "errors.auth_required")
		return

	feed_id = a.input("feed")
	if not feed_id:
		a.error.label(400, "errors.no_feed_specified")
		return

	user_id = a.user.identity.id
	feed_data = feed_by_id(user_id, feed_id)
	if not feed_data:
		a.error.label(404, "errors.feed_not_found")
		return

	feed_id = feed_data["id"]
	if not check_access(a, feed_id, "view"):
		a.error.label(403, "errors.feed_is_private")
		return

	# Look up mode from token
	token = a.input("token")
	mode = "posts"
	if token:
		rss_row = mochi.db.row("select mode from rss where token=? and entity=?", token, feed_id)
		# The token authorises one feed. check_access above resolves against the
		# token's issuer, so it passes for any feed that issuer owns.
		if not rss_row:
			a.error.label(403, "errors.feed_is_private")
			return
		mode = rss_row["mode"]

	topic, hub = rss_topic(token, "/" + mochi.entity.fingerprint(feed_id) + "/rss", feed_id)
	if hub:
		a.header("Link", "<" + hub + '>; rel="hub", <' + topic + '>; rel="self"')
	a.header("Content-Type", "application/rss+xml; charset=utf-8")
	a.print(rss_document(feed_data, mode, rss_base(a, feed_id), topic, hub))

def rss_document(feed_data, mode, base, topic="", hub=""):
	"""A feed's web feed: its public posts and, in the all mode, their
	comments, newest first, linked under base, the address feeds answers at;
	naming this server's hub where the address is one of its topics (phase
	29)."""
	feed_id = feed_data["id"]
	feed_name = feed_data.get("name", mochi.app.label("feed.name.fallback"))
	fingerprint = mochi.entity.fingerprint(feed_id)

	out = [rss_open(topic, hub)]
	out.append('<title>' + escape_xml(feed_name) + '</title>\n')
	out.append('<link>' + escape_xml(base + '/' + fingerprint) + '</link>\n')
	out.append('<description>' + escape_xml(mochi.app.label("rss.feed.description", name=feed_name)) + '</description>\n')

	# Public posts only: a web feed is read by anyone holding its address.
	if mode == "all":
		# Interleave posts and comments by date
		rows = mochi.db.rows("""
			select 'post' as type, id, '' as author, body, created from posts where feed=? and visibility='public'
			union all
			select 'comment' as type, id, name as author, body, created from comments where feed=? and post in (select id from posts where feed=? and visibility='public')
			order by created desc limit 100
		""", feed_id, feed_id, feed_id)
	else:
		rows = mochi.db.rows("select 'post' as type, id, '' as author, body, created from posts where feed=? and visibility='public' order by created desc limit 50", feed_id)

	if rows:
		out.append('<lastBuildDate>' + mochi.time.local(rows[0]["created"], "rfc822") + '</lastBuildDate>\n')

	for row in rows:
		item_id = row["id"]
		item_fp = mochi.entity.fingerprint(item_id) if mochi.text.valid(item_id, "entity") else item_id
		body = row["body"]
		if text_codepoints(body) > 500:
			body = text_cut(body, 500) + "..."

		link = base + "/" + fingerprint + "/" + item_fp

		# A post has no title of its own, and the feed's name on every item
		# would be all a reader lists; a comment is titled by its author.
		out.append('<item>\n')
		if row["type"] == "comment":
			out.append('<title>' + escape_xml(mochi.app.label("rss.item.comment_by", author=row["author"])) + '</title>\n')
		out.append('<link>' + escape_xml(link) + '</link>\n')
		out.append('<description>' + escape_xml(body) + '</description>\n')
		out.append('<pubDate>' + mochi.time.local(row["created"], "rfc822") + '</pubDate>\n')
		out.append('<guid isPermaLink="false">' + escape_xml(item_id) + '</guid>\n')
		if row["type"] == "post":
			item_tags = mochi.db.rows("select label from tags where object=?", item_id) or []
			for it in item_tags:
				out.append('<category>' + escape_xml(it["label"]) + '</category>\n')
		out.append('</item>\n')

	out.append('</channel>\n')
	out.append('</rss>')
	return "".join(out)

# ============================================================================
# Web feeds and replies from blogs (the federation plan, phase 29).
#
# WebSub: a source whose feed names a hub is subscribed there through core,
# and the hub's pushes poll it at once; its timer stays as a safety net. This
# server is also the hub of the feeds' own web feeds: each tokened address is
# a topic, announced whenever a post or comment changes what it shows.
# Webmention: a public post's page carries the post and names core's endpoint
# for the feed, so a page linking to it arrives as a comment - from anyone the
# feed does not deny (decided 2026-10-20) - and a public post tells the pages
# it links to.

RSS_TYPE = "application/rss+xml; charset=utf-8"

def web_protocols():
	"""Whether core speaks WebSub and Webmention: feeds runs on a core a
	release behind as well, which has neither."""
	return hasattr(mochi, "websub") and hasattr(mochi, "webmention")

def rss_open(topic, hub):
	"""A web feed's opening, naming this server's hub and the topic where
	the address is one."""
	out = '<?xml version="1.0" encoding="UTF-8"?>\n<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">\n<channel>\n'
	if hub:
		out += '<atom:link rel="hub" href="' + escape_xml(hub) + '"/>\n<atom:link rel="self" href="' + escape_xml(topic) + '"/>\n'
	return out

def address_domain(address):
	"""The host a web address names, without its port: the domain
	mochi.app.address takes."""
	parts = address.split("/")
	if len(parts) < 3:
		return ""
	host = parts[2]
	if host.startswith("["):
		return host[1:host.find("]")] if "]" in host else ""
	if host.count(":") == 1:
		host = host.split(":")[0]
	return host

def rss_address(feed=""):
	"""The address feeds answers at on the host of the server's public
	address for the request (mochi.app.address), under a route to the feed
	itself for a feed's own web feed; empty where the server has no public
	address, or where that host sends feeds' paths elsewhere."""
	domain = address_domain(mochi.server.url())
	return mochi.app.address(domain, entity=feed) if domain else ""

def rss_base(a, feed=""):
	"""The address a web feed served to a request links its items under: the
	one its topic is under (rss_address), so the items and the self link name
	one host even on a host the server does not serve, where the public
	address names another; else, with none, the request's own."""
	return rss_address(feed) or a.origin + a.base

def rss_topic(token, path, feed=""):
	"""A tokened web feed's address as a topic of this server's hub, and the
	hub's address: path under the address feeds answers at on the host of
	the server's public address for the request (rss_address), under a
	route to the feed itself for a feed's own web feed. Both empty without a
	token, where the server has no public address, or where that host sends
	the path elsewhere."""
	if not token or not web_protocols():
		return "", ""
	base = rss_address(feed)
	if not base:
		return "", ""
	topic = base + path + "?token=" + token
	hub = mochi.websub.hub(topic, token)
	if not hub:
		return "", ""
	return topic, hub

def function_websub_topic(context, key, topic):
	"""Whether a tokened web feed is still published at the topic, as the hub
	takes a subscription to it: its feed is still here, and the topic is
	still the address rss_topic gives it where feeds answers on the topic's
	host (mochi.app.address), so a route made or moved since does not leave
	a subscription to an address that no longer serves it."""
	row = mochi.db.row("select entity from rss where token=?", key)
	domain = address_domain(topic)
	if not row or not domain:
		return False
	if row["entity"] == "*":
		base = mochi.app.address(domain)
		return base != "" and topic == base + "/rss?token=" + key
	if not mochi.db.exists("select 1 from feeds where id=?", row["entity"]):
		return False
	base = mochi.app.address(domain, entity=row["entity"])
	return base != "" and topic == base + "/" + mochi.entity.fingerprint(row["entity"]) + "/rss?token=" + key

def function_websub_content(context, key, topic):
	"""A tokened web feed's document, as the hub sends it to subscribers:
	linked where feeds answers on the topic's host (mochi.app.address), under
	a route to the feed itself for a feed's own web feed, as the document
	fetched at the topic is; none where that host sends feeds' paths
	elsewhere."""
	row = mochi.db.row("select entity, mode from rss where token=?", key)
	domain = address_domain(topic)
	if not row or not domain:
		return None
	if row["entity"] == "*":
		identity = service_identity()
		base = mochi.app.address(domain)
		if not identity or not base:
			return None
		return {"content": rss_all_document(identity["id"], row["mode"], base, topic, mochi.websub.hub(topic, key)), "type": RSS_TYPE}
	feed = mochi.db.row("select * from feeds where id=?", row["entity"])
	base = mochi.app.address(domain, entity=feed["id"]) if feed else ""
	if not base:
		return None
	return {"content": rss_document(feed, row["mode"], base, topic, mochi.websub.hub(topic, key)), "type": RSS_TYPE}

def websub_announce(feed_id, table):
	"""Tell the subscribers of the web feeds a change shows in: a post's in
	the feed's and the all-feeds web feeds, a comment's in those of the all
	mode."""
	if not web_protocols():
		return
	for r in mochi.db.rows("select token, mode from rss where entity=? or entity='*'", feed_id) or []:
		if table == "comments" and r["mode"] != "all":
			continue
		mochi.websub.publish(r["token"])

def websub_follow(source, result):
	"""Subscribe a web feed source at the hub its feed names, as the address
	the feed names itself by, or let the subscription go where it names
	none."""
	if not web_protocols():
		return
	hub = result.get("hub", "")
	if hub:
		mochi.websub.subscribe(source["id"], result.get("self", "") or source["url"], hub)
	elif mochi.websub.get(source["id"]):
		mochi.websub.unsubscribe(source["id"])

def websub_pushed(source_id):
	"""Whether a hub pushes a source's changes, so its timer may run long."""
	if not web_protocols():
		return False
	held = mochi.websub.get(source_id)
	return held != None and held["state"] == "active"

def function_websub_notify(context, source):
	"""A hub's push for a source: polled now, through the feed's scheduled
	poll, which keeps one poll of a feed at a time. A source that is gone
	lets its subscription go."""
	row = mochi.db.row("select id, feed from sources where id=?", source)
	if not row:
		mochi.websub.unsubscribe(source)
		return None
	mochi.db.execute("update sources set next=? where id=?", mochi.time.now(), source)
	mochi.schedule.after("schedule_sources_poll", {"feed": row["feed"]}, 1)
	return None

def webmention_page(og, feed, post):
	"""A public post's page as servers read it: the post itself as an
	h-entry, so a page it links to can confirm the link, and the endpoint for
	mentions of it."""
	if not web_protocols():
		return
	text = post["body"]
	if post.get("format", "markdown") != "markdown":
		text = fediverse_plain(text)
	og["entry"] = {"content": mochi.text.markdown(text), "author": feed["name"], "url": post_link(feed["id"], post["id"]), "published": post["created"]}
	endpoint = mochi.webmention.endpoint(feed["id"])
	if endpoint:
		og["links"] = (og.get("links") or []) + [{"rel": "webmention", "href": endpoint}]

def webmention_send(feed, post_id, bodies, post):
	"""Tell the pages a post links to that it does, the post's page the
	source: on its creation, its edits - naming the links before and after -
	and its deletion. A post for followers alone, a post brought from a
	source, and a post in a feed no stranger may read tell nobody, as no page
	they link to could see them."""
	if not web_protocols() or not post or post.get("visibility", "public") == "followers":
		return
	if mochi.db.exists("select 1 from source_posts where post=?", post_id):
		return
	if not check_event_access(None, feed["id"], "view"):
		return
	source = post_link(feed["id"], post_id)
	if not source:
		return
	targets = []
	for body in bodies:
		for link in mochi.text.links(body or ""):
			if link not in targets:
				targets.append(link)
	if targets:
		mochi.webmention.send(source, targets)

def webmention_post(feed, target):
	"""The post of a feed's a mention names, by the last segment of its
	page's path; None for a post for followers alone."""
	path = target.split("#")[0].split("?")[0].rstrip("/")
	post_id = path.split("/")[-1] if path else ""
	if not post_id:
		return None
	post = mochi.db.row("select * from posts where id=? and feed=?", post_id, feed["id"])
	if not post or post.get("visibility", "public") == "followers":
		return None
	return post

def webmention_origin(link):
	"""A web link's scheme, host and port, lowercased: the origin of the page
	it names, or '' for a link that names none."""
	if not safe_link(link):
		return ""
	scheme, rest = link.strip().split("://", 1)
	host = rest.split("/", 1)[0].split("?", 1)[0].split("#", 1)[0].split("@")[-1].lower()
	if not host:
		return ""
	return scheme.lower() + "://" + host

def webmention_denied(feed_id, subject):
	"""Whether the feed blocks someone, by a rule naming them that denies
	them the feed itself: the denials above a level granted (access_ceiling)
	limit what they may do, and are judged where they do it."""
	for rule in (mochi.access.list.resource("feed/" + feed_id) or []):
		if rule.get("subject") == subject and not rule.get("grant") and rule.get("operation") in ("view", "*"):
			return True
	return False

def function_webmention_receive(context, source, target, entity, deleted, kind="mention", author=None, content="", url="", published=0, final=""):
	"""A page's mention of a public post here, checked by core: a reply or
	a mention is a comment by the page's author, where the feed lets them or
	anyone comment, a like a reaction, and a repost or a bookmark is not
	shown. A mention sent again replaces its comment; one whose page is gone,
	or no longer links, takes it away. Final is the address the source ended
	at where it redirected, the page core read.

	A comment or a like is the page's, known by the page's address: a source
	that redirects is only a way to it, and another address leading to the
	same page finds the same comment rather than a copy of its own, which it
	could later edit by leading elsewhere. Only the comments and likes web
	mentions made are found, never one from another network at that
	address."""
	feed = mochi.db.row("select * from feeds where id=?", entity)
	if not feed:
		return None
	post = webmention_post(feed, target)
	if not post:
		return None
	page = safe_link(str(final or "")) or source
	# A source that now leads elsewhere no longer serves the page whose
	# comment or like is kept under its own address: that one goes, rather
	# than staying beside the one the page read makes.
	if page != source:
		earlier = mochi.db.row("select * from comments where post=? and remote=? and account=''", post["id"], source)
		if earlier:
			comment_delete_from_network(earlier)
		if mochi.db.exists("select 1 from reactions where post=? and comment='' and subscriber=? and remote=?", post["id"], source, source):
			reaction_from_network("post", post, source, "", "")
	existing = mochi.db.row("select * from comments where post=? and remote=? and account=''", post["id"], page)
	if deleted:
		if existing:
			comment_delete_from_network(existing)
		if mochi.db.exists("select 1 from reactions where post=? and comment='' and subscriber=? and remote=?", post["id"], page, page):
			reaction_from_network("post", post, page, "", "")
		return None
	if not check_event_access(None, feed["id"], "view"):
		return None
	author = author if type(author) == "dict" else {}
	# Core confirmed that the page links here, not that the person it names
	# wrote it, so the author it claims is taken only on the page's own
	# origin: a claim to someone elsewhere, such as a person the feed lets
	# comment, is the page's own. The page is the one core read, where the
	# source redirected, so an open redirect on a site the feed trusts does not
	# lend that site's origin to a page elsewhere.
	claimed = safe_link(str(author.get("url", "") or ""))
	actor = claimed if claimed and webmention_origin(claimed) == webmention_origin(page) else page
	name = str(author.get("name", "") or "")[:200] or page
	if webmention_denied(feed["id"], actor) or webmention_denied(feed["id"], source) or webmention_denied(feed["id"], page):
		return None
	if kind == "like":
		reaction_from_network("post", post, page, name, "like", remote=page)
		return None
	if kind not in ("reply", "mention"):
		return None
	body = str(content or "")[:5000]
	# A page now naming another author is no longer the comment it made: that
	# one goes, and the page is judged afresh as its new author's.
	if existing and existing["subscriber"] != actor:
		comment_delete_from_network(existing)
		existing = None
	if existing:
		if existing["body"] != body:
			comment_edit_from_network(existing, body, mochi.time.now())
		return None
	# A page's author has no standing with the feed, as a subscriber or a
	# follower has, so only a rule letting them, or anyone, comment admits
	# their mention as a comment (decided 2026-12-16); a comment already taken
	# follows its page, as one from another network follows its note.
	if network_comment(feed["id"], actor, signed=False) != True:
		return None
	now = mochi.time.now()
	created = number(published)
	if created <= 0 or created > now:
		created = now
	comment_from_network({"id": ""}, post, "", actor, name, safe_link(str(url or "")) or page, body, "text", page, created)
	return None

# ============================================================================
# Accounts on other networks (the federation plan, phase 12).
#
# A public feed publishes to a list of the user's accounts, empty by default
# (decision 27): the linked Mastodon and Bluesky accounts, and the hosted
# fediverse (phase 15) and Bluesky (phase 18) accounts. Each post is copied to each
# account - text from markdown, cut to the network's limit with a link back,
# the attachments that fit uploaded with their descriptions and the rest left
# to the link (decision 24) - and the copy's id kept per post and account so
# edits and deletes follow (decision 25) and subscribers learn of it (decision
# 31). An account is also a source: its home timeline or its own posts, under
# the sources system, with the record of every copy published keeping a poll
# from bringing one back and a sourced post from going back to where it came
# from (decisions 30 and 32). The account's history can be imported, its
# notifications reach the bell, and a continuing archive of it is kept in the
# user's own storage.

# The networks a feed publishes to through linked accounts, and those it
# publishes to through hosted accounts (phases 15 and 18).
PUBLISH_TYPES = ["mastodon", "bluesky"]
HOSTED_TYPES = ["fediverse", "bluesky"]

# The source types an account offers, and every source type polled on a
# schedule, with the SQL fragment that selects those.
ACCOUNT_SOURCE_TYPES = ["account/timeline", "account/posts"]
# The sources a schedule fetches: a person followed through a hosted fediverse
# account (account set, the person an https id) is pushed to instead, and
# never polled (phase 17); a person on Bluesky (a did) is polled whether
# followed through an account or not, since Bluesky pushes nothing to a
# follower (phase 19), as are Bluesky custom feeds and lists.
BLUESKY_FEED_TYPES = ["generator/posts", "list/posts"]
POLLED_SQL = "(type in ('rss', 'tag/posts', 'account/timeline', 'account/posts', 'generator/posts', 'list/posts') or (type='person/posts' and (account='' or url like 'did:%')))"

# What Bluesky accepts (the constants of its lexicons): a post of 300 graphemes,
# four images of a megabyte each or one video of fifty, alternative text of a
# thousand characters.
BLUESKY_CHARACTERS = 300
BLUESKY_IMAGES = 4
BLUESKY_IMAGE_BYTES = 1000000
BLUESKY_VIDEO_BYTES = 50000000
BLUESKY_DESCRIPTION = 1000

# What a Mastodon server takes when its limits were not read at the link.
MASTODON_CHARACTERS = 500
MASTODON_ATTACHMENTS = 4
MASTODON_IMAGE_BYTES = 16000000
MASTODON_VIDEO_BYTES = 99000000
MASTODON_DESCRIPTION = 1500

# How many items one poll, import or backup step reads before it books the
# next, within the compute limit a handler has.
ACCOUNT_PAGE = 40
IMPORT_PAGES = 5

# Seconds between runs of the accounts' jobs - notifications every run, the
# backup once a day.
ACCOUNT_JOBS_INTERVAL = 300
# How far back a like from Bluesky is checked for being taken back, and how
# many pages of a record's likes the index is asked for at most.
BLUESKY_LIKES_WINDOW = 30 * 86400
BLUESKY_LIKERS_PAGES = 10
BACKUP_INTERVAL = 86400
# The most a linked Bluesky account's repository may take of the user's
# storage; the busiest accounts' run to around a hundred megabytes.
REPOSITORY_MAXIMUM = 1 << 30

# === The accounts ===

def publishable(acc):
	"""Whether an account is one a feed may publish to: a linked account on a
	network that takes posts, or a hosted fediverse or Bluesky account."""
	if acc.get("hosted"):
		return acc.get("type") in HOSTED_TYPES
	return acc.get("type") in PUBLISH_TYPES

# The provider an existing account on a network is linked through, where it
# is not the network's own name.
LINKED_THROUGH = {"fediverse": "mastodon"}

def networks_offered(names):
	"""Of the networks named, those the server offers the user an account on:
	it hosts accounts there, or an existing one there may be linked."""
	hosted = mochi.account.networks() or []
	linkable = [p.get("type") for p in (mochi.account.providers() or []) if p.get("link")]
	return [n for n in names if n in hosted or LINKED_THROUGH.get(n, n) in linkable]

def publish_accounts():
	"""The user's accounts a feed may publish to or read from."""
	return [acc for acc in (mochi.account.list() or []) if publishable(acc)]

def publish_account(id):
	"""One such account by id, or None."""
	if not id:
		return None
	acc = mochi.account.get(id)
	if not acc or not publishable(acc):
		return None
	return acc

def hosted_fediverse(acc):
	return bool(acc.get("hosted")) and acc.get("type") == "fediverse"

def hosted_bluesky(acc):
	return bool(acc.get("hosted")) and acc.get("type") == "bluesky"

def account_present(acc):
	"""An account as the client sees it in a publish list or a picker."""
	return {"id": acc["id"], "type": acc["type"], "identifier": acc.get("identifier", ""), "name": acc.get("name") or acc.get("label") or "", "server": acc.get("server", ""), "hosted": bool(acc.get("hosted")), "url": acc.get("url", "")}

def publish_list(feed_id):
	"""The ids of the accounts a feed publishes to."""
	return [row["account"] for row in mochi.db.rows("select account from publish where feed=? order by created", feed_id)]

def publish_rows(feed_id):
	return mochi.db.rows("select account, created from publish where feed=?", feed_id)

# === The copies ===

def copy_present(row):
	return {"address": row["address"], "network": row["network"], "remote": row["remote"], "url": row.get("url", "")}

def copies_present(post_id):
	"""A post's copies on other networks, for the client and for events."""
	return [copy_present(row) for row in mochi.db.rows("select address, network, remote, url from copies where post=? order by created", post_id)]

def copies_by_posts(post_ids):
	"""{post: [copies]} for many posts in one query."""
	result = {}
	if not post_ids:
		return result
	marks = ",".join(["?" for _ in post_ids])
	for row in mochi.db.rows("select post, address, network, remote, url from copies where post in (" + marks + ") order by created", *post_ids):
		result.setdefault(row["post"], []).append(copy_present(row))
	return result

# copies_maximum bounds how many copies on other networks a subscriber keeps
# for one post: one per account the feed publishes to.
copies_maximum = 32

def copies_store(post_id, copies):
	"""Keep the copies a post event carries, as a subscriber (decision 31)."""
	if not listlike(copies):
		return
	mochi.db.execute("delete from copies where post=? and account=''", post_id)
	for c in list(copies)[:copies_maximum]:
		if type(c) != "dict":
			continue
		address, network, remote, url = str(c.get("address", "")), str(c.get("network", "")), str(c.get("remote", "")), safe_link(str(c.get("url", "")))
		if not address or not remote or len(address) > 500 or len(remote) > 2000:
			continue
		mochi.db.execute("insert or ignore into copies (post, account, address, network, remote, url, created) values (?, '', ?, ?, ?, ?, ?)", post_id, address, network, remote, url, mochi.time.now())

def copy_record(feed_id, post_id, acc, result):
	"""Record a copy just published and what the record of it says."""
	remote = str(result.get("id", ""))
	if not remote:
		return None
	url = str(result.get("url", "") or "")
	now = mochi.time.now()
	mochi.db.execute("insert or replace into copies (post, account, address, network, remote, url, created) values (?, ?, ?, ?, ?, ?, ?)",
		post_id, acc["id"], acc.get("identifier", ""), acc["type"], remote, url, now)
	published_record(feed_id, remote)
	return {"address": acc.get("identifier", ""), "network": acc["type"], "remote": remote, "url": url}

def published_record(feed_id, remote):
	"""Note a remote id as one of this feed's own copies, so no poll brings it
	back and nothing publishes it again (decision 30)."""
	if remote:
		mochi.db.execute("insert or ignore into published (feed, remote) values (?, ?)", feed_id, remote)

def published_has(feed_id, remotes):
	for remote in remotes:
		if remote and mochi.db.exists("select 1 from published where feed=? and remote=?", feed_id, remote):
			return True
	return False

# === Text ===

def text_codepoints(s):
	return len([c for c in s.codepoints()])

def text_fit(s, n):
	"""The longest start of s, in whole codepoints, that fits in n bytes."""
	out = []
	size = 0
	for c in s.codepoints():
		size += len(c)
		if size > n:
			break
		out.append(c)
	return "".join(out)

def text_cut(s, n):
	"""The first n codepoints of s."""
	if n <= 0:
		return ""
	out = []
	i = 0
	for c in s.codepoints():
		if i >= n:
			break
		out.append(c)
		i += 1
	return "".join(out)

def publish_text(body, format):
	"""A post's body as the text a network shows."""
	if format == "markdown":
		return mochi.text.plain(body)
	return body

def publish_excerpt(text, limit, link, omitted):
	"""The text within a network's limit (decision 24): whole where it fits
	and nothing was left out, else an excerpt with the link back; the link
	alone where the server has no public address to link to."""
	if text_codepoints(text) <= limit and not omitted:
		return text
	tail = ("\n\n" + link) if link else ""
	room = limit - text_codepoints(tail) - 1
	if room < 1:
		return text_cut(link, limit)
	excerpt = text_cut(text, room).rstrip()
	if text_codepoints(text) > room:
		excerpt += ELLIPSIS
	return excerpt + tail

def post_link(feed_id, post_id):
	"""The absolute address of a post here: where feeds answers for the
	post's feed (mochi.app.address) on the host of the server's public
	address for the request, under a route to the app or to the feed itself;
	empty where the server has no address, or that host sends the feed's
	paths elsewhere."""
	domain = address_domain(mochi.server.url())
	base = mochi.app.address(domain, entity=feed_id) if domain else ""
	if not base:
		return ""
	return base + post_path(feed_id, post_id)

def post_link_for(feed_id, post_id, acc):
	"""The address a copy of a post on an account links back to: for an
	account hosted here, the post where this app answers on the account's own
	domain for the post's feed (mochi.app.address), under a route to the app
	or to the feed itself, which names no other domain of this server's, or
	nothing where that domain sends the feed's paths elsewhere; else
	post_link."""
	if acc and acc.get("hosted") and acc.get("domain"):
		address = mochi.app.address(acc["domain"], entity=feed_id)
		if not address:
			return ""
		return address + post_path(feed_id, post_id)
	return post_link(feed_id, post_id)

def sourced_text(source, text):
	"""A sourced post as it goes out under the user's own account: the
	source's name first (decision 30)."""
	name = source.get("name", "")
	return (name + ": " + text) if name and not text.startswith(name) else text

# === Attachments (decision 24) ===

def attachment_media(att):
	"""image, video or '' for an attachment the networks do not take."""
	name = att.get("name", "")
	if attachment_is_image(name):
		return "image"
	if mochi.file.type(name) == "video/mp4":
		return "video"
	return ""

def attachment_bytes(att, maximum):
	"""An attachment's bytes within maximum: the file itself, or for an image
	over the limit its preview variant; None when nothing fits."""
	file = attachment_filename(att["id"], att["name"])
	size = number(att.get("size", 0))
	if size and size <= maximum:
		data = mochi.file.read(file, maximum)
		if data != None:
			return data
	if attachment_media(att) == "image":
		variant = mochi.image.variant(file, "preview")
		if variant:
			data = mochi.cache.read(variant, maximum)
			if data != None:
				return data
	return None

def publish_media(acc, attachments, limits, unsent=None):
	"""Upload the attachments that fit a network's count, size and type, in
	the post's order, the kind of the first eligible one deciding where the
	network takes one kind per post. An attachment whose upload fails goes
	into unsent, said for the user (unsent_text), as the copy goes out
	without it. Answers (uploads, omitted)."""
	eligible = [att for att in attachments if attachment_media(att)]
	omitted = len(eligible) < len(attachments)
	if not eligible:
		return ([], omitted)
	kind = attachment_media(eligible[0])
	count = limits["video"] if kind == "video" else limits["images"]
	maximum = limits["video_bytes"] if kind == "video" else limits["image_bytes"]
	uploads = []
	for att in eligible:
		if attachment_media(att) != kind or len(uploads) >= count:
			omitted = True
			continue
		data = attachment_bytes(att, maximum)
		if data == None:
			omitted = True
			continue
		description = text_cut(att.get("description") or att.get("caption") or "", limits["description"])
		# Typed by the bytes: an image over the limit goes as its preview, and
		# a WebP's preview is a JPEG.
		upload = mochi.account.upload(acc["id"], data, attachment_sniff(data) or mochi.file.type(att["name"]), name=att.get("name", "file"), description=description)
		if not upload or not upload.get("id"):
			omitted = True
			if unsent != None:
				unsent.append(unsent_text(acc, att, upload))
			continue
		uploads.append({"upload": upload, "kind": kind, "description": description})
	return (uploads, omitted)

def unsent_text(acc, att, upload):
	"""What a copy on an account went without, in the user's language: the
	file whose upload failed, and why where core says (mochi.account.upload)."""
	failed = upload.get("error") if upload and type(upload.get("error")) == "dict" else {}
	account = acc.get("identifier", "") or acc.get("label", "") or acc.get("type", "")
	name = att.get("name", "") or "file"
	if failed.get("message"):
		return mochi.app.label("publish.unsent_because", account=account, name=name, reason=str(failed["message"]))
	return mochi.app.label("publish.unsent", account=account, name=name)

def mastodon_limits(acc):
	"""The account's server's limits, as whole numbers: the stored ones come
	back from JSON as decimals, which a byte count or a cut cannot take."""
	limits = acc.get("limits") or {}
	return {
		"characters": int(number(limits.get("characters")) or MASTODON_CHARACTERS),
		"images": int(number(limits.get("attachments")) or MASTODON_ATTACHMENTS),
		"video": 1,
		"image_bytes": int(number(limits.get("image")) or MASTODON_IMAGE_BYTES),
		"video_bytes": int(number(limits.get("video")) or MASTODON_VIDEO_BYTES),
		"description": int(number(limits.get("description")) or MASTODON_DESCRIPTION),
	}

BLUESKY_LIMITS = {"characters": BLUESKY_CHARACTERS, "images": BLUESKY_IMAGES, "video": 1, "image_bytes": BLUESKY_IMAGE_BYTES, "video_bytes": BLUESKY_VIDEO_BYTES, "description": BLUESKY_DESCRIPTION}

# === Publishing ===

def bluesky_facets(text):
	"""The rich text of a post record: each link, @handle and #tag in the
	text as a facet over its byte range, a mention carrying the identifier
	its handle resolves to. Byte ranges, as the network counts them."""
	facets = []
	position = 0
	for token in text.split():
		start = text.find(token, position)
		if start < 0:
			continue
		position = start + len(token)
		word = token.rstrip(".,;:!?)]}\"'")
		if not word:
			continue
		index = {"byteStart": start, "byteEnd": start + len(word)}
		if (word.startswith("https://") and len(word) > 8) or (word.startswith("http://") and len(word) > 7):
			facets.append({"index": index, "features": [{"$type": "app.bsky.richtext.facet#link", "uri": word}]})
		elif word.startswith("@") and "." in word and len(word) > 3:
			found = mochi.account.resolve(word[1:])
			if found and found.get("network") == "bluesky" and found.get("id"):
				facets.append({"index": index, "features": [{"$type": "app.bsky.richtext.facet#mention", "did": found["id"]}]})
		elif word.startswith("#") and len(word) > 1 and len(word) <= 65 and word[1:].isalnum():
			facets.append({"index": index, "features": [{"$type": "app.bsky.richtext.facet#tag", "tag": word[1:]}]})
	return facets

def publish_object(acc, text, link, attachments, source, features=None, quote=None, unsent=None):
	"""The object a post becomes on an account's network, in that network's
	own form (mochi.account.object.create), with the text cut and the
	attachments that fit; on Mastodon its visibility, content warning,
	sensitive flag, language and poll (phase 17); on Bluesky its links,
	mentions and hashtags as facets, its language, and the Bluesky post it
	quotes as an embedded record (phase 19)."""
	features = features or post_features({})
	limits = mastodon_limits(acc) if acc["type"] == "mastodon" else BLUESKY_LIMITS
	uploads, omitted = publish_media(acc, attachments, limits, unsent)
	if source:
		text = sourced_text(source, text)
		link = source.get("link", "") or link
	body = publish_excerpt(text, limits["characters"], link, omitted or bool(source))
	if acc["type"] == "mastodon":
		object = {"status": body, "visibility": {"followers": "private"}.get(features["visibility"], features["visibility"])}
		if uploads:
			object["media_ids"] = [u["upload"]["id"] for u in uploads]
		if features["warning"]:
			object["spoiler_text"] = features["warning"]
		if features["sensitive"]:
			object["sensitive"] = True
		if features["language"]:
			object["language"] = features["language"].split("-")[0]
		poll = features.get("poll")
		if poll and not uploads:
			expires = max(number(poll.get("expires", 0)) - mochi.time.now(), POLL_DURATION_MINIMUM)
			object["poll"] = {"options": [o["name"] for o in poll["options"]], "expires_in": expires, "multiple": bool(poll.get("multiple"))}
		return object
	object = {"$type": "app.bsky.feed.post", "text": body}
	facets = bluesky_facets(body)
	if facets:
		object["facets"] = facets
	if features["language"]:
		object["langs"] = [features["language"]]
	media = None
	if uploads:
		if uploads[0]["kind"] == "video":
			media = {"$type": "app.bsky.embed.video", "video": uploads[0]["upload"]["data"], "alt": uploads[0]["description"]}
		else:
			media = {"$type": "app.bsky.embed.images", "images": [{"image": u["upload"]["data"], "alt": u["description"]} for u in uploads]}
	quoted = None
	if type(quote) == "dict" and quote.get("network") == "bluesky" and str(quote.get("id", "")).startswith("at://") and quote.get("cid"):
		quoted = {"$type": "app.bsky.embed.record", "record": {"uri": str(quote["id"]), "cid": str(quote["cid"])}}
	if quoted and media:
		object["embed"] = {"$type": "app.bsky.embed.recordWithMedia", "record": quoted, "media": media}
	elif quoted:
		object["embed"] = quoted
	elif media:
		object["embed"] = media
	return object

def publish_announce(acc, source):
	"""A sourced post from the same network, untransformed, goes out as the
	network's own share of the original (decision 30): a boost on Mastodon, a
	repost on Bluesky. Answers {id, url} or None."""
	item = source.get("item") or {}
	if hosted_fediverse(acc):
		# An Announce of the original from the hosted account (phase 17).
		remote = str(item.get("id", "") or source.get("remote", ""))
		if not remote:
			return None
		return mochi.account.announce(acc["id"], remote)
	if acc["type"] == "mastodon":
		status = str(item.get("id", ""))
		if not status:
			return None
		answer = mochi.account.request(acc["id"], "POST", "v1/statuses/" + status + "/reblog")
		if not answer or answer.get("status", 0) < 200 or answer.get("status", 0) > 299 or type(answer.get("data")) != "dict":
			return None
		return mastodon_copy(answer["data"])
	uri, cid = item.get("uri", ""), item.get("cid", "")
	if not uri or not cid:
		return None
	return mochi.account.object.create(acc["id"], {"$type": "app.bsky.feed.repost", "subject": {"uri": uri, "cid": cid}}, key=uri + "|" + acc["id"])

def mastodon_copy(status):
	return {"id": str(status.get("id", "")), "url": str(status.get("url", "") or status.get("uri", ""))}

def publish_post(feed, post_id, body, format, attachments, accounts=None, source=None, post=None, unsent=None):
	"""Publish a post to the accounts given, else the feed's list; a public
	feed only (decision 27). A sourced post, a web feed's item or another
	Mochi feed's post (source: remote, name, link, network, transformed,
	created), goes out as a copy carrying the source's name and link, never
	again as a copy already published, and only to accounts added before it
	arrived (decision 30). A post that is not public goes to
	the networks that have a visibility (the fediverse, Mastodon) and not to
	Bluesky. Answers the copies made."""
	if feed.get("privacy", "public") != "public":
		return []
	feed_id = feed["id"]
	rows = publish_rows(feed_id)
	if accounts != None:
		rows = [{"account": a, "created": 0} for a in accounts]
	if not rows:
		return []
	if source and published_has(feed_id, [source.get("remote", "")]):
		return []
	features = post_features(post) if post else post_features({})
	quote = None
	if post:
		data = json.decode(post.get("data", "") or "{}", {})
		quote = data.get("quote") if type(data) == "dict" else None
	text = publish_text(body, format)
	copies = []
	for row in rows:
		acc = publish_account(row["account"])
		if not acc:
			continue
		link = post_link_for(feed_id, post_id, acc)
		if source and number(row.get("created", 0)) > number(source.get("created", 0)):
			continue
		if features["visibility"] != "public" and acc["type"] not in ("fediverse", "mastodon"):
			continue
		if mochi.db.exists("select 1 from copies where post=? and account=?", post_id, acc["id"]):
			continue
		# A post another of the user's feeds brought links to it as the
		# account's own copies do: on the account's domain where it is hosted
		# here, never through the host the post was made on.
		sourced = source
		if source and source.get("network") == "mochi" and source.get("feed") and source.get("remote"):
			sourced = dict(source)
			sourced["link"] = post_link_for(source["feed"], source["remote"], acc)
		if hosted_fediverse(acc):
			object = fediverse_note(acc, feed, post_id, body, format, link, attachments, sourced, features)
		else:
			object = publish_object(acc, text, link, attachments, sourced, features, quote, unsent)
		# A sourced post may wait for the relay's budget on a hosted Bluesky
		# account (decision 30).
		# "fail/publish" on a development server has every network refuse.
		result = None if development("fail/publish", False) else mochi.account.object.create(acc["id"], object, key=post_id + "|" + acc["id"], sourced=bool(source))
		if not result:
			mochi.log.warn("Feeds could not publish post %s to %s", post_id, acc.get("identifier", acc["id"]))
			if unsent != None:
				unsent.append(mochi.app.label("publish.failed", account=acc.get("identifier", "") or acc.get("label", "") or acc.get("type", "")))
			continue
		copy = copy_record(feed_id, post_id, acc, result)
		if copy:
			copies.append(copy)
	if source and copies:
		published_record(feed_id, source.get("remote", ""))
	return copies

# How long, in seconds, a publishing step may run before another takes over
# what it left: longer than a call can run (core's Starlark time limit).
PUBLISH_LEASE = 600

# publishing_book books the copies of a post just made on the accounts the
# writer chose (accounts, a list) or the feed's own (None), for
# schedule_post_publish to make once the create has answered: only where the
# feed is public and has somewhere to publish, as publish_post would.
def publishing_book(feed, post_id, accounts, now):
	if feed.get("privacy", "public") != "public":
		return
	if accounts == None and not publish_rows(feed["id"]):
		return
	if accounts != None and not accounts:
		return
	mochi.db.execute("insert or replace into publishing (post, feed, accounts, state, unsent, created) values (?, ?, ?, 'pending', '', ?)",
		post_id, feed["id"], json.encode(accounts) if accounts != None else "", now)
	# "publish/delay" on a development server holds the step back.
	mochi.schedule.after("schedule_post_publish", {"post": post_id}, development("publish/delay", 0))

# publishing_by_posts -> {post: {state, unsent?}} for the posts of the list
# whose copies are still being made ('pending') or could not all be made
# ('failed', with what they went without).
def publishing_by_posts(post_ids):
	result = {}
	if not post_ids:
		return result
	marks = ",".join(["?" for _ in post_ids])
	for row in mochi.db.rows("select post, state, unsent from publishing where post in (" + marks + ")", *post_ids) or []:
		entry = {"state": row["state"]}
		if row["state"] == "failed":
			lines = json.decode(row["unsent"], []) if row["unsent"] else []
			entry["unsent"] = [str(line) for line in lines] if listlike(lines) else []
		result[row["post"]] = entry
	return result

# schedule_post_publish makes the copies of a post on other networks that
# its create booked (publishing_book), tells the subscribers of those made
# (post/copies), and keeps on the post, and tells the writer by a
# notification, what they went without: an account that took no copy, a file
# a copy went without. A step that dies part way is followed by its lease
# run, which makes only the copies still missing (publish_post skips an
# account holding one, and each network keys its create on the post); the
# lease run books none of its own, and holds the post as failed while it
# works, so a post is never left publishing for good.
def schedule_post_publish(e):
	if e.source != "schedule":
		return
	post_id = e.data.get("post", "")
	booked = mochi.db.row("select * from publishing where post=?", post_id) if type(post_id) == "string" and post_id else None
	if not booked or (booked["state"] != "pending" and not e.data.get("retry")):
		return
	post = mochi.db.row("select * from posts where id=?", post_id)
	feed = mochi.db.row("select * from feeds where id=?", booked["feed"])
	if not post or not feed:
		mochi.db.execute("delete from publishing where post=?", post_id)
		return
	lease = None
	if e.data.get("retry"):
		mochi.db.execute("update publishing set state='failed', unsent=? where post=?", json.encode([mochi.app.label("publish.interrupted")]), post_id)
	else:
		lease = mochi.schedule.after("schedule_post_publish", {"post": post_id, "retry": True}, development("publish/lease", PUBLISH_LEASE))
	accounts = json.decode(booked["accounts"], None) if booked["accounts"] else None
	if accounts != None and not listlike(accounts):
		accounts = []
	unsent = []
	copies = publish_post(feed, post_id, post["body"], post.get("format", "markdown"), attachment_list(post_id), accounts, None, post, unsent)
	if copies:
		broadcast_event(feed["id"], "post/copies", {"post": post_id, "copies": copies_present(post_id)})
	if unsent:
		mochi.db.execute("update publishing set state='failed', unsent=? where post=?", json.encode(unsent), post_id)
		send_notification(feed["id"], "publish", mochi.app.label("notifications.title.publish"), "\n".join(unsent), post_id, post_url(feed["id"], post_id))
	else:
		mochi.db.execute("delete from publishing where post=?", post_id)
	if lease:
		mochi.schedule.cancel(lease.id)
	# The writer's pages read the post again, its copies and their state:
	# with no sender, which a page would take for its own change and skip.
	broadcast_websocket(feed["id"], {"type": "post/edit", "feed": feed["id"], "post": post_id})

def publish_update(feed, post_id, body, format, attachments, post=None, unsent=None):
	"""A new version of a post reaches each copy (decision 25), copies on
	accounts since removed from the list included."""
	rows = mochi.db.rows("select account, remote from copies where post=? and account!=''", post_id)
	if not rows:
		return copies_present(post_id)
	features = post_features(post if post else (mochi.db.row("select * from posts where id=?", post_id) or {}))
	text = publish_text(body, format)
	for row in rows:
		acc = publish_account(row["account"])
		if not acc:
			continue
		link = post_link_for(feed["id"], post_id, acc)
		if hosted_fediverse(acc):
			object = fediverse_note(acc, feed, post_id, body, format, link, attachments, None, features)
		else:
			object = publish_object(acc, text, link, attachments, None, features, unsent=unsent)
		result = mochi.account.object.update(acc["id"], row["remote"], object)
		if not result:
			mochi.log.warn("Feeds could not update the copy of post %s on %s", post_id, acc.get("identifier", acc["id"]))
			continue
		if result.get("id") and result["id"] != row["remote"]:
			mochi.db.execute("update copies set remote=?, url=? where post=? and account=?", str(result["id"]), str(result.get("url", "") or ""), post_id, acc["id"])
			published_record(feed["id"], str(result["id"]))
	return copies_present(post_id)

def publish_delete(post_id):
	"""Withdraw every copy of a post (decision 25). The record of their ids
	stays, so a poll never brings one back. The pages it linked to are told
	(phase 29), and its web feeds' subscribers."""
	post = mochi.db.row("select * from posts where id=?", post_id)
	feed = mochi.db.row("select * from feeds where id=?", post["feed"]) if post else None
	if feed:
		webmention_send(feed, post_id, [post["body"]], post)
		websub_announce(feed["id"], "posts")
	for row in mochi.db.rows("select account, remote from copies where post=? and account!=''", post_id):
		acc = publish_account(row["account"])
		if acc:
			mochi.account.object.delete(acc["id"], row["remote"])
	mochi.db.execute("delete from copies where post=?", post_id)
	mochi.db.execute("delete from publishing where post=?", post_id)
	mochi.db.execute("delete from images where post=?", post_id)

def publish_forget(feed_id, account_id):
	"""Delete the feed's copies on one account, when the user chooses to as
	the account leaves the list. Answers how many."""
	rows = mochi.db.rows("select post, remote from copies where account=? and post in (select id from posts where feed=?)", account_id, feed_id)
	acc = publish_account(account_id)
	for row in rows:
		if acc:
			mochi.account.object.delete(acc["id"], row["remote"])
		mochi.db.execute("delete from copies where post=? and account=?", row["post"], account_id)
	return len(rows)

# The source types whose posts are someone else's on another network: a feed
# never publishes them on through its accounts (decision 30).
NETWORK_SOURCE_TYPES = ["tag/posts", "person/posts", "account/timeline", "account/posts", "generator/posts", "list/posts"]

# How many stray copies one step withdraws: each may be a request to the
# network.
WITHDRAW_BATCH = 20

def copies_stray(limit):
	"""Copies that should not be on their network: of a post since deleted, as
	removing a source with its posts leaves them (or detached from one, see
	source_remove), or of a post from another network that earlier versions
	published on, which recorded the post's own id as published. A boost the
	user chose records only its own id, and stays."""
	marks = ",".join(["?" for _ in NETWORK_SOURCE_TYPES])
	return mochi.db.rows("select c.post, c.account, c.remote from copies c where c.account!='' and (not exists (select 1 from posts p where p.id=c.post) or exists (select 1 from source_posts sp join sources s on s.id=sp.source join published d on d.feed=s.feed and d.remote=sp.guid where sp.post=c.post and s.type in (" + marks + "))) limit ?", *(NETWORK_SOURCE_TYPES + [limit]))

def copies_withdraw_start():
	"""Book the withdrawal of the stray copies, where there are any and none
	is booked already."""
	if not copies_stray(1):
		return
	for se in mochi.schedule.list():
		if se.event == "schedule_copies_withdraw":
			return
	mochi.schedule.after("schedule_copies_withdraw", {}, 0)

def schedule_copies_withdraw(e):
	"""Withdraw a batch of stray copies from their networks, booking the next
	batch while any remain. The next batch is booked and each copy forgotten
	before its withdrawal is asked for: a network that refuses one, or an
	object already gone, ends this step and not the sweep."""
	if e.source != "schedule":
		return
	rows = copies_stray(WITHDRAW_BATCH)
	if not rows:
		return
	mochi.schedule.after("schedule_copies_withdraw", {}, 5)
	for row in rows:
		mochi.db.execute("delete from copies where post=? and account=?", row["post"], row["account"])
		acc = publish_account(row["account"])
		if acc:
			mochi.account.object.delete(acc["id"], row["remote"])

def publish_feed_delete(feed_id):
	"""A deleted feed takes its copies with it, and the Bluesky custom feeds
	it was published as."""
	for row in mochi.db.rows("select id from posts where feed=?", feed_id):
		publish_delete(row["id"])
	for row in mochi.db.rows("select account, uri from generators where feed=?", feed_id):
		if publish_account(row["account"]):
			mochi.account.object.delete(row["account"], row["uri"])
	mochi.db.execute("delete from generators where feed=?", feed_id)
	mochi.db.execute("delete from publish where feed=?", feed_id)
	mochi.db.execute("delete from published where feed=?", feed_id)

def publish_inputs(a):
	"""The accounts a post names for itself, overriding the feed's list: a
	JSON list of ids, or None when the post leaves it to the feed. Answers
	(accounts, ok)."""
	raw = a.input("accounts")
	if raw == None or raw == "":
		return (None, True)
	decoded = json.decode(raw, None)
	if type(decoded) != "list" or len(decoded) > 20:
		return (None, False)
	accounts = []
	for id in decoded:
		if type(id) != "string" or not publish_account(id):
			return (None, False)
		if id not in accounts:
			accounts.append(id)
	return (accounts, True)

# === Actions ===

def publish_feed(a):
	"""The feed an action names, when the caller owns it, else None having
	answered."""
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return None
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return None
	if not is_feed_owner(a.user.identity.id, feed):
		a.error.label(403, "errors.access_denied")
		return None
	return feed

def action_publish_list(a):
	"""The accounts the feed may publish to and those it does, and the networks
	the server offers an account on, which Publish to shows a way to set up
	where the user has none. A private feed publishes nowhere, and is answered
	why, for Publish to to say."""
	feed = publish_feed(a)
	if not feed:
		return
	if feed.get("privacy", "public") != "public":
		a.error.label(403, "errors.feed_not_public")
		return
	a.json({"accounts": [account_present(acc) for acc in publish_accounts()], "publish": publish_list(feed["id"]), "copies": publish_counts(feed["id"]), "generators": publish_generators(feed["id"]), "offered": networks_offered(["fediverse", "bluesky"])})

def publish_generators(feed_id):
	"""The generator record the feed is published as from each hosted Bluesky
	account, by account."""
	return {row["account"]: row["uri"] for row in mochi.db.rows("select account, uri from generators where feed=?", feed_id)}

def action_generator_set(a):
	"""Publish the feed as a Bluesky custom feed from one of the owner's hosted
	Bluesky accounts, or stop: a generator record naming this server, which
	Bluesky asks for the feed's posts (phase 19)."""
	feed = publish_feed(a)
	if not feed:
		return
	acc = publish_account(a.input("account", ""))
	if not acc or not hosted_bluesky(acc):
		a.error.label(404, "errors.account_not_found")
		return
	on = str(a.input("on", "")).lower() in ("true", "1", "on", "yes")
	existing = mochi.db.row("select uri from generators where feed=? and account=?", feed["id"], acc["id"])
	if on and not existing:
		if feed.get("privacy", "public") != "public":
			a.error.label(400, "errors.feed_not_public")
			return
		record = {"$type": "app.bsky.feed.generator", "displayName": text_cut(feed["name"], 24), "description": ""}
		result = mochi.account.object.create(acc["id"], record, key="generator|" + feed["id"] + "|" + acc["id"])
		if not result or not result.get("id"):
			a.error.label(502, "errors.generator_not_published")
			return
		mochi.db.execute("insert or replace into generators (feed, account, uri, created) values (?, ?, ?, ?)", feed["id"], acc["id"], str(result["id"]), mochi.time.now())
	elif not on and existing:
		mochi.account.object.delete(acc["id"], existing["uri"])
		mochi.db.execute("delete from generators where feed=? and account=?", feed["id"], acc["id"])
	a.json({"generators": publish_generators(feed["id"])})

def function_atproto_skeleton(context, account, feed, cursor, limit):
	"""The posts of a feed published as a Bluesky custom feed, newest first,
	as the records Bluesky knows them by: a post from Bluesky by its own
	record, one of the feed's own by its copy through the account (phase 19).
	The cursor is the created time and id of the last post answered; a bare
	time is one this app gave before the id was added."""
	row = mochi.db.row("select feed from generators where account=? and uri=?", account, feed)
	if not row:
		return {"posts": []}
	text = str(cursor) if cursor else ""
	place = page_cursor(text, "", False) if ":" in text else page_cursor("", text, False)
	if place == False:
		return {"posts": []}
	page_filter, page_args = page_where(place, "p.")
	limit = min(max(number(limit) or 50, 1), 100)
	sql = "select p.id, p.data, p.created, c.remote as copy from posts p left join copies c on c.post=p.id and c.account=? where p.feed=? and p.visibility!='followers'" + page_filter + " order by p.created desc, p.id desc limit ?"
	rows = mochi.db.rows(sql, [account, row["feed"]] + page_args + [limit])
	posts = []
	for p in rows:
		record = post_record(p)
		copy = str(p.get("copy", "") or "")
		uri = record["uri"] if record else (copy if copy.startswith("at://") else "")
		if uri:
			posts.append(uri)
	out = {"posts": posts}
	if len(rows) == limit:
		out["cursor"] = page_next(rows, False, 0, 0, limit)[1]
	return out

def publish_counts(feed_id):
	"""How many copies the feed holds on each account."""
	counts = {}
	for row in mochi.db.rows("select account, count(*) as n from copies where account!='' and post in (select id from posts where feed=?) group by account", feed_id):
		counts[row["account"]] = row["n"]
	return counts

def action_publish_set(a):
	"""Put one account on the feed's publish list or take it off (account,
	on), or set the whole list (accounts, from clients a release older). The
	copies on an account that leaves it are kept, and counted in the answer
	so the client can offer to delete them. A change of one account leaves
	the rest of the list as it stands, so two changes made at once, in two
	pages or on two devices, do not overwrite each other."""
	feed = publish_feed(a)
	if not feed:
		return
	if feed.get("privacy", "public") != "public":
		a.error.label(400, "errors.feed_not_public")
		return
	before = publish_list(feed["id"])
	account = a.input("account")
	if account != None:
		on = a.input("on", "")
		if type(account) != "string" or on not in ("true", "false") or (on == "true" and not publish_account(account)):
			a.error.label(400, "errors.invalid_accounts")
			return
		if on == "true":
			accounts = before if account in before else before + [account]
		else:
			accounts = [id for id in before if id != account]
	else:
		accounts, ok = publish_inputs(a)
		if not ok:
			a.error.label(400, "errors.invalid_accounts")
			return
		accounts = accounts or []
	now = mochi.time.now()
	for id in accounts:
		publish_add(feed["id"], id, now)
	for id in before:
		if id not in accounts:
			mochi.db.execute("delete from publish where feed=? and account=?", feed["id"], id)
	ensure_account_jobs()
	counts = publish_counts(feed["id"])
	a.json({"publish": accounts, "kept": {id: counts.get(id, 0) for id in before if id not in accounts and counts.get(id, 0)}})

def publish_add(feed_id, id, now):
	"""Put an account on a feed's publish list, with the address and page of
	a hosted one, for the follow control, which runs with no user and so
	cannot ask for the account."""
	mochi.db.execute("insert or ignore into publish (feed, account, created) values (?, ?, ?)", feed_id, id, now)
	acc = publish_account(id)
	if acc and hosted_fediverse(acc):
		mochi.db.execute("update publish set address=?, url=? where feed=? and account=?", acc.get("identifier", ""), acc.get("url", ""), feed_id, id)

def action_publish_forget(a):
	"""Delete the feed's copies on an account, as offered when it leaves the list."""
	feed = publish_feed(a)
	if not feed:
		return
	account = a.input("account", "")
	if not account:
		a.error.label(400, "errors.account_is_required")
		return
	a.json({"deleted": publish_forget(feed["id"], account)})

# === Sources ===

def account_source_name(kind, acc):
	label = "source.account.timeline" if kind == "account/timeline" else "source.account.posts"
	return mochi.app.label(label, name=acc.get("identifier", ""))

def sources_add_account(a, feed, kind, account_id, name):
	"""A linked account as a source: its home timeline or its own posts
	(decision 32). Nothing before now is read - history is imported on
	request - so the poll starts from the moment the source was added."""
	feed_id = feed["id"]
	acc = publish_account(account_id)
	if not acc:
		a.error.label(404, "errors.account_not_linked")
		return
	if mochi.db.exists("select 1 from sources where feed=? and type=? and url=?", feed_id, kind, acc["id"]):
		a.error.label(400, "errors.source_exists")
		return
	if not name:
		name = account_source_name(kind, acc)
	source_id = mochi.uid()
	now = mochi.time.now()
	base = 300
	mochi.db.execute("insert into sources (id, feed, type, url, name, credibility, base, max, interval, next, jitter, changed, fetched, since) values (?, ?, ?, ?, ?, 100, ?, 86400, ?, ?, 60, ?, ?, ?)",
		source_id, feed_id, kind, acc["id"], name, base, base, now + base + 60, now, now, now)
	mochi.schedule.after("schedule_sources_poll", {"feed": feed_id}, base)
	ensure_sources_watchdog()
	ensure_account_jobs()
	source = mochi.db.row("select * from sources where id=?", source_id)
	return {"data": {"source": source, "ingested": 0}}

def account_item(acc, item, sender=None):
	"""One timeline or posts item in a network's own form as a sourced post:
	remote ids, created, text, link, image, author, and the item for an
	announce. None for an item that is not a post. On the fediverse, sender
	is whom the item is known to come from (fediverse_item)."""
	if type(item) != "dict":
		return None
	if acc["type"] == "fediverse":
		return fediverse_item(acc, item, sender)
	if acc["type"] == "mastodon":
		status = item
		boosted = ""
		if type(item.get("reblog")) == "dict":
			status = item["reblog"]
			boosted = str((item.get("account") or {}).get("display_name") or (item.get("account") or {}).get("acct") or "")
		author = status.get("account") or {}
		text = strip_html(status.get("content", "") or "")
		spoiler = status.get("spoiler_text", "") or ""
		if spoiler:
			text = spoiler + "\n\n" + text
		image = ""
		for media in status.get("media_attachments") or []:
			if type(media) == "dict" and media.get("type") == "image":
				image = safe_link(str(media.get("url", "") or media.get("preview_url", "")))
				break
		return {
			"remotes": [str(status.get("id", "")), str(status.get("uri", "")), str(item.get("id", ""))],
			"guid": str(status.get("uri", "") or status.get("id", "")),
			"created": mochi.time.parse(str(status.get("created_at", ""))) or 0,
			"text": text,
			"html": str(status.get("content", "") or ""),
			"link": safe_link(str(status.get("url", "") or status.get("uri", ""))),
			"image": image,
			"author": str(author.get("display_name") or author.get("acct") or ""),
			"boosted": boosted,
			"item": {"id": str(status.get("id", ""))},
		}
	post = item.get("post") if type(item.get("post")) == "dict" else item
	record = post.get("record") or {}
	author = post.get("author") or {}
	uri = str(post.get("uri", ""))
	rkey = uri.rsplit("/", 1)[-1] if "/" in uri else ""
	handle = str(author.get("handle", "") or author.get("did", ""))
	did = str(author.get("did", "") or "")
	image = ""
	embed = post.get("embed") or {}
	images = embed.get("images") if type(embed) == "dict" else None
	if listlike(images) and images and type(images[0]) == "dict":
		image = safe_link(str(images[0].get("fullsize", "") or images[0].get("thumb", "")))
	reason = item.get("reason") if type(item.get("reason")) == "dict" else None
	boosted = ""
	if reason and str(reason.get("$type", "")).endswith("#reasonRepost"):
		by = reason.get("by") or {}
		boosted = str(by.get("displayName") or by.get("handle") or "")
	# The labels the labellers the account follows put on the post or its
	# author (phase 19): a label that hides it drops it, any other travels as
	# the post's content warning with the sensitive flag.
	labels = bluesky_labels(post.get("labels"), author.get("labels"))
	if labels == None:
		return None
	out = {
		"remotes": [uri],
		"guid": uri,
		"created": mochi.time.parse(str(record.get("createdAt", ""))) or 0,
		"text": str(record.get("text", "") or ""),
		"html": "",
		"link": ("https://bsky.app/profile/" + handle + "/post/" + rkey) if handle and rkey else "",
		"image": image,
		"author": str(author.get("displayName") or handle),
		"boosted": boosted,
		"item": {"uri": uri, "cid": str(post.get("cid", ""))},
		# The person's identifier and the record, for a reply, a like or a
		# boost of the post from a hosted account (phase 19).
		"actor": did if mochi.text.valid(did, "author") else "",
		"remote": uri,
		"record": {"uri": uri, "cid": str(post.get("cid", ""))},
		"warning": ", ".join(labels),
		"sensitive": bool(labels),
		"reply": type(record.get("reply")) == "dict",
	}
	if type(record.get("langs")) in ("list", "tuple") and record["langs"]:
		out["language"] = language_tag(record["langs"][0])
	return out

def bluesky_labels(post_labels, author_labels):
	"""The label values on a post and its author: None for a label that hides
	the post (the hide and takedown labels, and a labeller's negated label
	drops nothing), else the values, sorted, to show as a warning."""
	values = {}
	for labels in (post_labels, author_labels):
		if type(labels) not in ("list", "tuple"):
			continue
		for label in labels:
			if type(label) != "dict" or label.get("neg"):
				continue
			value = str(label.get("val", "") or "")
			if value in ("!hide", "!takedown", "!suspend"):
				return None
			if value and value != "!warn" and value != "!no-unauthenticated":
				values[value] = True
	return sorted(values.keys())

def poll_account_source(source, user_id=None, deadline=None):
	"""Read the newest page of an account source and make posts of what is
	new: not seen by this source, not one of the feed's own copies, not older
	than the source. Answers (count, complete)."""
	now = mochi.time.now()
	acc = publish_account(source["url"])
	new_count = 0
	complete = True
	if acc:
		if source["type"] == "account/timeline":
			page = mochi.account.timeline(acc["id"], limit=ACCOUNT_PAGE)
		else:
			page = mochi.account.posts(acc["id"], limit=ACCOUNT_PAGE)
		feed = mochi.db.row("select * from feeds where id=?", source["feed"])
		new_count, complete = ingest_account_items(feed, source, acc, (page or {}).get("items") or [], user_id, deadline)
	source_polled(source, new_count, now)
	return (new_count, complete)

def ingest_account_items(feed, source, acc, items, user_id, deadline, sender=None):
	"""Posts of the items a source's page brought that are new: not seen by
	this source, not one of the feed's own copies, not older than the source.
	sender is the person whose posts the page is, where it is one person's
	(account_item). Answers (count, complete)."""
	new_count = 0
	complete = True
	for raw in items:
		if deadline != None and mochi.time.now() >= deadline:
			complete = False
			break
		if ingest_account_item(feed, source, acc, account_item(acc, raw, sender), user_id):
			new_count += 1
	return (new_count, complete)

def ingest_account_item(feed, source, acc, item, user_id):
	"""A post of an item a source brought, where it is new: not seen by this
	source, not one of the feed's own copies, not older than the source.
	Answers whether a post was made."""
	if not item or not item["guid"] or not item["text"] and not item["image"]:
		return False
	# Older than the source is before the second it was added: a post made
	# in that same second is new to it.
	if item["created"] and item["created"] < number(source.get("since", 0)):
		return False
	# Seen by any of the feed's sources, not only this one: a home timeline
	# carries the account's own statuses, and two timelines can both follow
	# one person. An item's guid is its network's own id for it, so the same
	# guid is the same post.
	if mochi.db.exists("select 1 from source_posts sp join posts p on p.id=sp.post where sp.guid=? and p.feed=?", item["guid"], feed["id"]):
		return False
	if published_has(feed["id"], item["remotes"]):
		return False
	# A reply a comment went out as through the account is that comment,
	# never a post of its own.
	if replied_has(acc["id"], item["remotes"]):
		return False
	# A followed person's reply is their part of a conversation, not a post
	# of the feed; one to the feed's own post is its comment already. The
	# fediverse's items leave replies out the same way. A boost of one is
	# still a post.
	if source.get("type") == "person/posts" and item.get("reply") and not item.get("boosted"):
		return False
	return sourced_post(feed, source, acc, item, user_id)

def replied_has(account_id, remotes):
	"""Whether any of these ids is a reply a comment went out as through the
	account (decision 31)."""
	for remote in remotes:
		if remote and mochi.db.exists("select 1 from replies where account=? and remote=?", account_id, remote):
			return True
	return False

def source_polled(source, new_count, now):
	"""Book the source's next poll: the base interval after news, twice the
	last one up to the maximum after none."""
	new_interval = source["base"] if new_count > 0 else min(source["interval"] * 2, source["max"])
	if new_count > 0:
		mochi.db.execute("update sources set changed=? where id=?", now, source["id"])
	jitter = source["jitter"]
	next_poll = now + new_interval + (mochi.time.now() % max(jitter, 1))
	mochi.db.execute("update sources set interval=?, next=?, fetched=? where id=?", new_interval, next_poll, now, source["id"])

def sourced_post(feed, source, acc, item, user_id):
	"""Store an account item as a post of the feed, as an RSS item is stored.
	It is someone else's post on another network, so it is never published
	on through the feed's accounts (decision 30). Answers whether a post was
	made."""
	feed_id = feed["id"]
	text = item["text"]
	link = item["link"]
	fields = {"title": "", "description": text, "link": link}
	t_action, t_fields = transform_post(source.get("transform", ""), feed_id, fields)
	if t_action == "drop":
		return False
	transformed = t_fields.get("description") != text or t_fields.get("link") != link
	if transformed:
		text = t_fields.get("description", text)
		link = safe_link(t_fields.get("link", link)) or link
	author = item["author"]
	parts = [p for p in [text, link] if p]
	body = printable("\n\n".join(parts))
	if not body:
		return False
	data = {"rss": {"title": "", "link": link, "html": "" if transformed else item["html"], "source": author}}
	if safe_link(item["image"]):
		data["rss"]["image"] = safe_link(item["image"])
	if item["boosted"]:
		data["rss"]["shared"] = item["boosted"]
	# A post from the fediverse carries its author, who boosted it, its media,
	# its poll and its emoji (phase 17), and a quote of the post it quotes.
	for key in ["person", "boost", "media", "poll", "emoji", "record"]:
		if item.get(key):
			data[key] = item[key]
	if item.get("quote"):
		quote = sanitize_quote(mochi.url.quote(item["quote"]))
		if quote:
			data["quote"] = quote
	data = sanitize_post_data(data)
	features = {}
	if item.get("actor"):
		features = {"author": item["actor"], "remote": item.get("remote", ""), "visibility": item.get("visibility") or "public", "warning": item.get("warning", ""), "sensitive": 1 if item.get("sensitive") else 0, "language": item.get("language", "")}
	created = item["created"] or mochi.time.now()
	post_id = mochi.uid()
	mmdd = compute_mmdd(created)
	credibility = source.get("credibility", 100)
	mochi.db.execute("insert into posts (id, feed, body, data, format, created, updated, mmdd, credibility) values (?, ?, ?, ?, ?, ?, ?, ?, ?)",
		post_id, feed_id, body, json.encode(data), "markdown" if transformed else "text", created, created, mmdd, credibility)
	if features:
		clause, values = features_sql(features)
		mochi.db.execute("update posts set " + clause + " where id=?", *(values + [post_id]))
	mochi.db.execute("insert into source_posts (source, post, guid) values (?, ?, ?) on conflict do nothing", source["id"], post_id, item["guid"])
	winner = mochi.db.row("select post from source_posts where source=? and guid=?", source["id"], item["guid"])
	if not winner or winner["post"] != post_id:
		mochi.db.execute("delete from posts where id=?", post_id)
		return False
	mochi.db.commit.fire("posts", "insert", post_id)
	post_event = {"id": post_id, "created": created, "body": body, "data": data, "credibility": credibility}
	post_event.update(features)
	if feed.get("ai_mode", "") in ("tag", "tag+deduplicate"):
		mochi.schedule.after("schedule_ai_tag", {"feed": feed_id, "post": post_id, "broadcast": True}, 0)
	else:
		broadcast_event(feed_id, "post/create", post_event, user_id)
	set_feed_updated(feed_id)
	return True

def publish_sourced(feed_id, post_id, body, format, source):
	"""A post that arrived from any source - an RSS item, another feed's post -
	goes on to the feed's accounts (decision 30)."""
	feed = mochi.db.row("select * from feeds where id=?", feed_id)
	if not feed or not publish_rows(feed_id):
		return []
	return publish_post(feed, post_id, body, format, [], None, source)

def poll_source(source, user_id=None, deadline=None):
	"""Poll one source of any scheduled type."""
	if source["type"] in ACCOUNT_SOURCE_TYPES:
		return poll_account_source(source, user_id, deadline)
	if source["type"] in PERSON_TYPES:
		return poll_person_source(source, user_id, deadline)
	if source["type"] in BLUESKY_FEED_TYPES:
		return poll_bluesky_feed_source(source, user_id, deadline)
	return poll_rss_source(source, user_id, deadline)

# === Import ===

def action_import(a):
	"""Bring an account's history into the feed: its posts, or its bookmarks
	into the feed and into Saved. Imported posts are recorded as the feed's
	own and never published (decision 30). A long history continues in
	scheduled steps; the answer says how many this step brought and whether
	more follow."""
	feed = publish_feed(a)
	if not feed:
		return
	acc = publish_account(a.input("account", ""))
	if not acc:
		a.error.label(404, "errors.account_not_linked")
		return
	kind = a.input("kind", "")
	if kind not in IMPORT_KINDS:
		a.error.label(400, "errors.invalid_import")
		return
	count, more = import_step(feed, acc, kind, "", a.user.identity.id)
	answer = {"imported": count, "more": more}
	if kind == "follows":
		answer["waiting"] = waiting_servers(feed["id"])
	a.json(answer)

IMPORT_KINDS = ["posts", "bookmarks", "follows"]

def import_step(feed, acc, kind, cursor, user_id):
	"""Up to IMPORT_PAGES pages of the account's posts or bookmarks into the
	feed, or a step of its follows as sources; the next step is booked when
	more remain. Answers (count, more)."""
	if kind == "follows":
		return import_follows_step(feed, acc, cursor, user_id)
	count = 0
	pages = 0
	for _ in range(IMPORT_PAGES):
		if kind == "posts":
			page = mochi.account.posts(acc["id"], cursor=cursor, limit=ACCOUNT_PAGE)
		else:
			page = import_bookmarks_page(acc, cursor)
		if not page:
			return (count, False)
		for raw in page.get("items") or []:
			item = account_item(acc, raw)
			if not item or not item["guid"] or published_has(feed["id"], item["remotes"]):
				continue
			post_id = import_post(feed, item)
			if not post_id:
				continue
			published_record(feed["id"], item["guid"])
			for remote in item["remotes"]:
				published_record(feed["id"], remote)
			if kind == "bookmarks":
				mochi.db.execute("insert or ignore into saved (id, user, feed, post, data, created) values (?, ?, ?, ?, ?, ?)", mochi.uid(), user_id, feed["id"], post_id, json.encode(saved_snapshot(mochi.db.row("select * from posts where id=?", post_id), feed)), mochi.time.now())
			count += 1
		cursor = page.get("cursor", "") or ""
		pages += 1
		if not cursor:
			if count:
				set_feed_updated(feed["id"])
			return (count, False)
	if count:
		set_feed_updated(feed["id"])
	mochi.schedule.after("schedule_import", {"feed": feed["id"], "account": acc["id"], "kind": kind, "cursor": cursor}, 2)
	return (count, True)

def import_bookmarks_page(acc, cursor):
	"""A page of the account's bookmarks in the network's own form."""
	if acc["type"] == "mastodon":
		query = {"limit": str(ACCOUNT_PAGE)}
		if cursor:
			query["max_id"] = cursor
		answer = mochi.account.request(acc["id"], "GET", "v1/bookmarks", query=query)
		items = answer.get("data") if answer and listlike(answer.get("data")) else []
		next = str(items[-1].get("id", "")) if items and type(items[-1]) == "dict" else ""
		return {"items": items, "cursor": next if len(items) >= ACCOUNT_PAGE else ""}
	query = {"limit": str(ACCOUNT_PAGE)}
	if cursor:
		query["cursor"] = cursor
	answer = mochi.account.request(acc["id"], "GET", "app.bsky.bookmark.getBookmarks", query=query)
	data = answer.get("data") if answer and type(answer.get("data")) == "dict" else {}
	items = []
	for bookmark in data.get("bookmarks") or []:
		if type(bookmark) == "dict" and type(bookmark.get("item")) == "dict":
			items.append({"post": bookmark["item"]})
	return {"items": items, "cursor": str(data.get("cursor", "") or "")}

def import_post(feed, item):
	"""Store an imported item as a post of the feed, dated when it was made."""
	body = printable("\n\n".join([p for p in [item["text"], item["link"]] if p]))
	if not body:
		return None
	data = {"rss": {"title": "", "link": item["link"], "html": item["html"], "source": item["author"]}}
	if safe_link(item["image"]):
		data["rss"]["image"] = safe_link(item["image"])
	created = item["created"] or mochi.time.now()
	post_id = mochi.uid()
	mochi.db.execute("insert into posts (id, feed, body, data, format, created, updated, mmdd, read) values (?, ?, ?, ?, 'text', ?, ?, ?, ?)",
		post_id, feed["id"], body, json.encode(data), created, created, compute_mmdd(created), created)
	mochi.db.commit.fire("posts", "insert", post_id)
	return post_id

def schedule_import(e):
	if e.source != "schedule":
		return
	user_id = e.user.identity.id if e.user else None
	kind = e.data.get("kind", "")
	if kind == "file":
		import_file_step(e.data.get("import", ""), user_id)
		return
	feed = mochi.db.row("select * from feeds where id=?", e.data.get("feed", ""))
	if kind == "waiting":
		if feed:
			waiting_step(feed, e.data.get("server", ""), user_id)
		return
	acc = publish_account(e.data.get("account", ""))
	if not feed or not acc or kind not in IMPORT_KINDS:
		return
	import_step(feed, acc, kind, e.data.get("cursor", ""), user_id)

# === The accounts' jobs: notifications and backup ===

def account_cursor(account, kind):
	row = mochi.db.row("select cursor, updated from account_cursors where account=? and kind=?", account, kind)
	return (row["cursor"], row["updated"]) if row else ("", 0)

def account_cursor_set(account, kind, cursor):
	mochi.db.execute("insert or replace into account_cursors (account, kind, cursor, updated) values (?, ?, ?, ?)", account, kind, cursor, mochi.time.now())

def job_accounts():
	"""The accounts the jobs cover: those in a publish list or a source. A
	hosted fediverse account has nothing for them: its notifications arrive
	at its inbox, and its posts are the feeds' own."""
	standin = development_standin().get("accounts") or []
	if type(standin) == "list" and standin and type(standin[0]) == "dict" and mochi.db.exists("select 1 from account_cursors where account=?", str(standin[0].get("id", ""))):
		return standin
	ids = {}
	for row in mochi.db.rows("select distinct account from publish"):
		ids[row["account"]] = True
	for row in mochi.db.rows("select distinct url from sources where type in ('account/timeline', 'account/posts')"):
		ids[row["url"]] = True
	# A hosted Bluesky account that follows for a feed has notifications at
	# the index to fetch (phase 19); a fediverse account's arrive at its inbox.
	for row in mochi.db.rows("select distinct account from sources where account!=''"):
		acc = publish_account(row["account"])
		if acc and hosted_bluesky(acc):
			ids[row["account"]] = True
	return [acc for acc in [publish_account(id) for id in ids] if acc and not hosted_fediverse(acc)]

def ensure_account_jobs():
	"""Keep the recurring job scheduled while any account is in use."""
	if not job_accounts():
		return
	for se in mochi.schedule.list():
		if se.event == "schedule_account_jobs":
			return
	mochi.schedule.every("schedule_account_jobs", {}, development("jobs/interval", ACCOUNT_JOBS_INTERVAL))

def schedule_account_jobs(e):
	if e.source != "schedule":
		return
	accounts = job_accounts()
	if not accounts:
		for se in mochi.schedule.list():
			if se.event == "schedule_account_jobs":
				se.cancel()
		return
	now = mochi.time.now()
	notify = development_standin().get("notify") != False
	for acc in accounts:
		if notify:
			notify_account(acc)
		if acc["type"] == "bluesky":
			bluesky_likes_check(acc)
		_, backed = account_cursor(acc["id"], "backup")
		if now - backed >= BACKUP_INTERVAL:
			backup_account(acc)

def notify_account(acc):
	"""The account's notifications since the last run, to the bell."""
	cursor, _ = account_cursor(acc["id"], "notifications")
	standin = development_standin()
	if development_standing(standin, acc):
		page = (standin.get("notifications") or {}).get(acc["id"]) or {"items": []}
	else:
		page = mochi.account.notifications(acc["id"], limit=ACCOUNT_PAGE)
	items = (page or {}).get("items") or []
	newest = ""
	fresh = []
	for raw in items:
		if type(raw) != "dict":
			continue
		id = str(raw.get("id", "") or raw.get("uri", "") or raw.get("cid", ""))
		if not id:
			continue
		if not newest:
			newest = id
		if id == cursor:
			break
		fresh.append(raw)
	if not cursor:
		# The first run marks where it starts; what came before is history.
		fresh = []
	for raw in reversed(fresh):
		# A reply, a like or a share that landed on a feed's post has told the
		# user there, in Mochi; the account's own notice of it would say it twice.
		notification = None if account_interaction(acc, raw) else account_notification(acc, raw)
		if notification:
			mochi.service.call("notifications", "send", "account", acc["id"], notification["title"], notification["body"], notification_link(notification["url"]),
				mochi.app.label("notifications.topic.account"), event="account:" + notification["id"])
	if newest:
		account_cursor_set(acc["id"], "notifications", newest)

def account_notification(acc, raw):
	"""One notification in the network's own form as title, body and link."""
	if acc["type"] == "mastodon":
		kind = str(raw.get("type", ""))
		actor = raw.get("account") or {}
		name = str(actor.get("display_name") or actor.get("acct") or "")
		status = raw.get("status") if type(raw.get("status")) == "dict" else {}
		url = safe_link(str(status.get("url", "") or actor.get("url", "") or ""))
		# A follow carries no status, and the bell refuses a notification
		# with no body: the follower's address is the body, as a follow at a
		# hosted account's inbox has it.
		acct = str(actor.get("acct", "") or "")
		if acct and "@" not in acct:
			host = str(actor.get("url", "") or "").removeprefix("https://").partition("/")[0]
			acct = acct + "@" + host if host else acct
		body = text_cut(strip_html(str(status.get("content", "") or "")), 200) or ("@" + acct if acct else "")
		labels = {"mention": "notifications.account.mention", "status": "notifications.account.posted", "reblog": "notifications.account.shared", "follow": "notifications.account.followed", "favourite": "notifications.account.liked", "update": "notifications.account.edited"}
		label = labels.get(kind, "")
		if not label:
			return None
		return {"id": str(raw.get("id", "")), "title": mochi.app.label(label, name=name), "body": body, "url": url}
	reason = str(raw.get("reason", ""))
	actor = raw.get("author") or {}
	name = str(actor.get("displayName") or actor.get("handle") or "")
	handle = str(actor.get("handle", ""))
	uri = str(raw.get("uri", ""))
	rkey = uri.rsplit("/", 1)[-1] if "/" in uri else ""
	labels = {"mention": "notifications.account.mention", "reply": "notifications.account.replied", "quote": "notifications.account.quoted", "repost": "notifications.account.shared", "like": "notifications.account.liked", "follow": "notifications.account.followed"}
	label = labels.get(reason, "")
	if not label:
		return None
	if reason in ("mention", "reply", "quote") and handle and rkey:
		url = "https://bsky.app/profile/" + handle + "/post/" + rkey
	elif handle:
		url = "https://bsky.app/profile/" + handle
	else:
		url = ""
	# A follow, a like or a repost record has no text, and the bell refuses a
	# notification with no body: the person's handle is the body instead.
	record = raw.get("record") if type(raw.get("record")) == "dict" else {}
	body = text_cut(str(record.get("text", "") or ""), 200) or ("@" + handle if handle else "")
	return {"id": uri or str(raw.get("cid", "")), "title": mochi.app.label(label, name=name), "body": body, "url": url}

def backup_account(acc):
	"""Add to the account's archive in the user's storage: the posts since the
	last backup, a month's worth a file, and on Bluesky the repository as
	exported by its server."""
	cursor, _ = account_cursor(acc["id"], "backup/posts")
	directory = "backups/" + acc["id"]
	newest = ""
	rows = []
	page = mochi.account.posts(acc["id"], limit=ACCOUNT_PAGE)
	for raw in (page or {}).get("items") or []:
		item = account_item(acc, raw)
		if not item or not item["guid"]:
			continue
		if not newest:
			newest = item["guid"]
		if item["guid"] == cursor:
			break
		rows.append(raw)
	if rows:
		name = directory + "/posts-" + mochi.time.local(mochi.time.now(), "date")[:7] + ".jsonl"
		existing = mochi.file.read(name) if mochi.file.exists(name) else None
		lines = [json.encode(raw) for raw in reversed(rows)]
		data = (str(existing) + "\n" if existing else "") + "\n".join(lines) + "\n"
		mochi.file.write(name, data)
	if newest:
		account_cursor_set(acc["id"], "backup/posts", newest)
	if acc["type"] == "bluesky" and not acc.get("hosted"):
		backup_repository(acc, directory)
	account_cursor_set(acc["id"], "backup", "")

def backup_repository(acc, directory):
	"""A linked Bluesky account's repository as its server exports it, beside
	its posts; a hosted account's is this server's own. Why the last attempt
	kept none is kept for Backups to say."""
	server = acc.get("server", "")
	did = (mochi.account.get(acc["id"]) or {}).get("did", "")
	failure = None
	if not server or not did:
		failure = {"reason": "identifier"}
	elif hasattr(mochi.account, "download"):
		# Streamed to the file: a busy account's repository runs to tens of
		# megabytes, past what media holds in memory.
		answer = mochi.account.download(acc["id"], "https://" + server + "/xrpc/com.atproto.sync.getRepo?did=" + did, directory + "/repository.car", maximum=REPOSITORY_MAXIMUM)
		if not answer.get("status"):
			failure = {"reason": "fetch", "server": server, "detail": str(answer.get("error", ""))[:200]}
		elif answer.get("status") != 200 or answer.get("error"):
			failure = {"reason": "answer", "server": server, "status": answer.get("status"), "detail": str(answer.get("error", ""))[:200]}
	else:
		# A core before download: media, up to ten megabytes.
		answer = mochi.account.media(acc["id"], "https://" + server + "/xrpc/com.atproto.sync.getRepo?did=" + did)
		if not answer:
			failure = {"reason": "fetch", "server": server}
		elif answer.get("status") != 200 or not answer.get("data"):
			failure = {"reason": "answer", "server": server, "status": answer.get("status") or 0, "detail": str(answer.get("data") or "")[:200]}
		else:
			mochi.file.write(directory + "/repository.car", answer["data"])
	if failure:
		mochi.log.info("feeds: the backup of %s kept no repository: %s", acc["id"], json.encode(failure))
	account_cursor_set(acc["id"], "backup/repository", json.encode(failure) if failure else "")

def backup_repository_failure(account):
	"""Why the last backup of a linked Bluesky account kept no repository, in
	the user's language, or "" when it kept one or none has run."""
	cursor, _ = account_cursor(account, "backup/repository")
	if not cursor:
		return ""
	failure = json.decode(cursor)
	if failure.get("reason") == "fetch" and failure.get("detail"):
		return mochi.app.label("backups.repository_error", server=failure.get("server", ""), detail=failure.get("detail", ""))
	if failure.get("reason") == "fetch":
		return mochi.app.label("backups.repository_fetch", server=failure.get("server", ""))
	if failure.get("reason") == "answer":
		return mochi.app.label("backups.repository_answer", server=failure.get("server", ""), status=str(int(failure.get("status") or 0)), detail=failure.get("detail", ""))
	return mochi.app.label("backups.repository_identifier")

def action_backups(a):
	"""The archive files of an account the feed publishes to."""
	feed = publish_feed(a)
	if not feed:
		return
	acc = publish_account(a.input("account", ""))
	if not acc:
		a.error.label(404, "errors.account_not_linked")
		return
	# An account none has been made for yet has no directory, which listing
	# refuses.
	directory = "backups/" + acc["id"]
	answer = {"files": sorted([str(entry) for entry in mochi.file.list(directory) or []]) if mochi.file.exists(directory) else []}
	if acc["type"] == "bluesky" and not acc.get("hosted"):
		answer["repository"] = backup_repository_failure(acc["id"])
	a.json(answer)

def action_backup_file(a):
	"""One archive file, for the owner to download."""
	feed = publish_feed(a)
	if not feed:
		return
	acc = publish_account(a.input("account", ""))
	name = mochi.file.clean(a.input("name", ""), 120)
	if not acc or not name or "/" in name:
		a.error.label(404, "errors.backup_not_found")
		return
	path = "backups/" + acc["id"] + "/" + name
	if not mochi.file.exists(path):
		a.error.label(404, "errors.backup_not_found")
		return
	a.write.file(path, storage=True)

# === Schema ===

def publish_schema_create():
	"""The tables publishing and the accounts' jobs keep, made at creation and
	by the migration alike."""
	mochi.db.execute("create table if not exists publish ( feed text not null, account text not null, created integer not null, address text not null default '', url text not null default '', primary key ( feed, account ) )")
	# A hosted account's address and page beside its id, so a visitor's follow
	# control, which runs with no user, can name it (phase 15).
	columns = [c["name"] for c in mochi.db.table("publish")]
	for column in ["address", "url"]:
		if column not in columns:
			mochi.db.execute("alter table publish add column " + column + " text not null default ''")
	mochi.db.execute("create table if not exists copies ( post text not null, account text not null default '', address text not null, network text not null, remote text not null, url text not null default '', created integer not null, primary key ( post, address ) )")
	mochi.db.execute("create table if not exists published ( feed text not null, remote text not null, primary key ( feed, remote ) )")
	replies_schema_create()
	mochi.db.execute("create table if not exists account_cursors ( account text not null, kind text not null, cursor text not null default '', updated integer not null default 0, primary key ( account, kind ) )")
	if not any([c["name"] == "since" for c in mochi.db.table("sources")]):
		mochi.db.execute("alter table sources add column since integer not null default 0")

# === Hosted fediverse accounts (the federation plan, phase 15) ===
#
# A hosted account publishes through core's ActivityPub engine, which signs and
# delivers as the account and serves what the account published under its id:
# the object a post becomes is built here, in the network's form, both when the
# post goes out and when another server asks for it (activitypub/object). The
# text goes whole, as sanitised HTML with mention links, since a receiving
# server shows a remote post of any length; the attachments that fit
# Mastodon's defaults go as links to this server's public attachment routes,
# the rest are left to the post's page, which the object names as its url
# (decision 24). A visitor from another network follows a feed's account from
# their own server through the follow control, which asks their server where
# to send them: the subscribe template WebFinger publishes.

# What Mastodon's defaults take of a post's attachments (decision 24).
FEDIVERSE_LIMITS = {"images": MASTODON_ATTACHMENTS, "video": 1, "image_bytes": MASTODON_IMAGE_BYTES, "video_bytes": MASTODON_VIDEO_BYTES, "description": MASTODON_DESCRIPTION}

# The public, as a Note addresses it.
FEDIVERSE_PUBLIC = "https://www.w3.org/ns/activitystreams#Public"

def fediverse_base(feed, acc=None):
	"""Where this app answers for the links of a feed's published post: on a
	hosted account's own domain, where its Note is served - a server may have
	no address of its own and serve only its people's domains - as a request
	there reaches the app or, under a route to the feed itself, the feed
	(mochi.app.address), and nothing where that domain sends the feed's paths
	elsewhere, as another domain of this server's would show the two share
	it; else where it answers for the feed on the host of this server's public
	address for the request, else nothing."""
	acc = acc or {}
	if acc.get("hosted") and acc.get("domain"):
		return mochi.app.address(acc["domain"], entity=feed)
	domain = address_domain(mochi.server.url())
	return mochi.app.address(domain, entity=feed) if domain else ""

def fediverse_attachment(feed_id, att, variant="", acc=None):
	"""An attachment as a Document in a Note: its public address where the
	post is served, as the attachment routes serve it, the preview variant for
	an image over the limit. None where there is no public address."""
	base = fediverse_base(feed_id, acc)
	fingerprint = mochi.entity.fingerprint(feed_id)
	if not base or not fingerprint:
		return None
	url = base + "/" + fingerprint + "/-/attachments/" + att["id"]
	if variant:
		url += "/" + variant
	document = {"type": "Document", "mediaType": mochi.file.type(att.get("name", "")), "url": url}
	description = text_cut(att.get("description") or att.get("caption") or "", FEDIVERSE_LIMITS["description"])
	if description:
		document["name"] = description
	return document

def fediverse_attachments(feed_id, attachments, acc=None):
	"""The attachments of a post that go in its Note: images and videos within
	Mastodon's defaults, in the post's order, the kind of the first deciding
	where one kind goes per post, as publish_media chooses them."""
	eligible = [att for att in attachments if attachment_media(att)]
	if not eligible:
		return []
	kind = attachment_media(eligible[0])
	count = FEDIVERSE_LIMITS["video"] if kind == "video" else FEDIVERSE_LIMITS["images"]
	maximum = FEDIVERSE_LIMITS["video_bytes"] if kind == "video" else FEDIVERSE_LIMITS["image_bytes"]
	documents = []
	for att in eligible:
		if attachment_media(att) != kind or len(documents) >= count:
			continue
		variant = ""
		if number(att.get("size", 0)) > maximum:
			if kind != "image":
				continue
			variant = "preview"
		document = fediverse_attachment(feed_id, att, variant, acc)
		if document:
			documents.append(document)
	return documents

def fediverse_plain(text):
	"""Plain text as markdown that renders to the same text: the characters
	markdown reads as markup escaped, each line its own paragraph."""
	lines = []
	for line in text.split("\n"):
		for mark in ["\\", "*", "_", "[", "]", "`", "#", ">", "~"]:
			line = line.replace(mark, "\\" + mark)
		lines.append(line.replace("<", "&lt;"))
	return "\n\n".join(lines)

def fediverse_note(acc, feed, post_id, body, format, link, attachments, source, features=None):
	"""The Note a post becomes on a hosted fediverse account: the text as HTML
	with mentions linked, hashtags left as text, since feeds has no page for
	one, and both tagged, the attachments that fit, the post's page as its
	url, and a sourced post's origin named first (decision
	30). Its content warning is the summary, its sensitive flag travels, its
	language names the content's, a poll makes it a Question, and its
	visibility sets the addressing: public to the public with the followers
	told, unlisted the other way about, followers-only to the followers alone
	(phase 17). Core gives it its id, its author and its time, and the public
	addressing unless the Note carries its own: it does when someone is
	mentioned, so that their server is told too."""
	features = features or post_features({})
	text = sourced_text(source, body) if source else body
	if format != "markdown":
		text = fediverse_plain(text)
	rendered = mochi.text.fediverse(text)
	note = {"type": "Note", "content": rendered["html"], "sensitive": bool(features["sensitive"]) or bool(features["warning"])}
	if features["warning"]:
		note["summary"] = features["warning"]
	if features["language"]:
		note["contentMap"] = {features["language"]: rendered["html"]}
	poll = features.get("poll")
	if poll:
		note["type"] = "Question"
		options = [{"type": "Note", "name": o["name"], "replies": {"type": "Collection", "totalItems": number(o.get("votes", 0))}} for o in poll["options"]]
		note["anyOf" if poll.get("multiple") else "oneOf"] = options
		note["votersCount"] = number(poll.get("voters", 0))
		if number(poll.get("expires", 0)) > 0:
			note["endTime"] = mochi.time.local(number(poll["expires"]), "rfc3339", timezone="UTC")
			if number(poll["expires"]) <= mochi.time.now():
				note["closed"] = note["endTime"]
	if acc.get("url") and features["visibility"] != "public":
		if features["visibility"] == "unlisted":
			note["to"] = [acc["url"] + "/followers"]
			note["cc"] = [FEDIVERSE_PUBLIC]
		else:
			note["to"] = [acc["url"] + "/followers"]
			note["cc"] = []
	if link:
		note["url"] = link
	if source and source.get("link"):
		note["url"] = source["link"]
	tags = []
	mentioned = []
	for mention in rendered["mentions"]:
		tag = {"type": "Mention", "name": mention["handle"], "href": mention["url"]}
		found = mochi.account.resolve(mention["handle"])
		if found and found.get("id"):
			tag["href"] = found["id"]
			mentioned.append(found["id"])
		tags.append(tag)
	for hashtag in rendered["hashtags"]:
		tags.append({"type": "Hashtag", "name": "#" + hashtag})
	if tags:
		note["tag"] = tags
	if mentioned and acc.get("url"):
		if features["visibility"] == "public":
			note["to"] = [FEDIVERSE_PUBLIC]
			note["cc"] = [acc["url"] + "/followers"] + mentioned
		else:
			note["cc"] = (note.get("cc") or []) + mentioned
	documents = fediverse_attachments(feed["id"], attachments or [], acc)
	if documents:
		note["attachment"] = documents
	return note

def function_activitypub_object(context, account, id):
	"""An object this feed published as a hosted account, as it stands now:
	core's engine asks for it when another server fetches it or reads the
	account's outbox. None where the copy is gone or the feed no longer
	public."""
	row = mochi.db.row("select post from copies where account=? and remote=?", account, id)
	if not row:
		# A reply the account published (decision 31), which a server that
		# reads what it is sent by its id fetches here.
		reply = mochi.db.row("select comment from replies where account=? and remote=?", account, id)
		comment = mochi.db.row("select id, post, parent, body from comments where id=?", reply["comment"]) if reply else None
		acc = mochi.account.get(account) if comment else None
		if not acc:
			return None
		return reply_made(acc, comment, comment["body"])
	post = mochi.db.row("select * from posts where id=?", row["post"])
	if not post:
		return None
	feed = mochi.db.row("select * from feeds where id=?", post["feed"])
	if not feed or feed.get("privacy", "public") != "public":
		return None
	source = None
	data = json.decode(post.get("data", "") or "{}", {})
	rss = data.get("rss") if type(data) == "dict" else None
	if type(rss) == "dict" and rss.get("source"):
		source = {"name": rss.get("source", ""), "link": safe_link(rss.get("link", ""))}
	acc = mochi.account.get(account)
	if not acc:
		return None
	return fediverse_note(acc, feed, post["id"], post["body"], post.get("format", "markdown"), post_link_for(feed["id"], post["id"], acc), attachment_list(post["id"]), source, post_features(post))

def function_featured(context, account):
	"""The objects a hosted account pins, for the fediverse's featured
	collection and Bluesky's pinned post: the copies of the pinned posts of
	the feeds publishing to it, newest pin first. Bluesky pins only a post of
	the account's own, which core picks out, so a repost's copy is passed
	over there."""
	return [row["remote"] for row in mochi.db.rows("select c.remote from copies c join posts p on p.id=c.post where c.account=? and p.pinned>0 order by p.pinned desc", account)]

def follow_accounts(feed_id):
	"""The hosted accounts a feed publishes to, as a visitor sees them: the
	address and the page kept on the publish list, nothing of the account
	itself, which a request with no user could not read."""
	return [{"address": row["address"], "url": row["url"]} for row in mochi.db.rows("select address, url from publish where feed=? and address!='' order by created", feed_id)]

def action_follow(a):
	"""The follow control of a public feed page: a visitor gives the handle of
	their account elsewhere, and is answered the page on their own server that
	follows the feed's account - the subscribe template their server publishes,
	with the account's address in it. Public, since the visitor has no account
	here; the lookup runs under the host policy and the limiter per host."""
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	if feed.get("privacy", "public") != "public":
		a.error.label(403, "errors.access_denied")
		return
	accounts = follow_accounts(feed["id"])
	if not accounts:
		a.error.label(404, "errors.account_not_found")
		return
	handle = a.input("handle", "").strip()
	if handle.startswith("@"):
		handle = handle[1:]
	if not handle or len(handle) > 255 or "@" not in handle or " " in handle:
		a.error.label(400, "errors.invalid_handle")
		return
	chosen = accounts[0]
	wanted = a.input("account", "")
	for acc in accounts:
		if wanted and acc["address"] == wanted:
			chosen = acc
	found = mochi.account.resolve(handle)
	if not found:
		a.error.label(404, "errors.server_not_found")
		return
	if not found.get("subscribe"):
		# GoToSocial, among others, publishes no page that takes an address
		# to follow: its people search for it in their own app instead.
		a.error.label(404, "errors.no_subscribe", address=chosen["address"])
		return
	a.json({"url": found["subscribe"].replace("{uri}", chosen["address"])})

# === Fediverse interactions (the federation plan, phase 16) ===
#
# What comes back to a hosted account from the fediverse. A reply to a post
# the feed published, or to a comment under it, becomes a comment by its
# author's own id on their network; a Like a reaction; an Announce a boost on
# the post; and the person's edits and deletes follow their comment. A follow,
# a mention, a boost and a like each raise a notification. Core's engine
# verifies every activity before activitypub/receive sees it, so what arrives
# here is from the actor it names; this side decides what it means to a feed.
# A reply is matched before it is mapped (decision 31): one that is a copy of
# a comment already held is not stored again. A comment on a post that is on
# another network goes out there too, as a reply from the commenter's own
# account, hosted or linked (decision 31, as changed 2026-10-30), and the
# comment's event carries the reply's ids for the owner to record. For linked
# accounts (decision 9): a reply or a like on a copy published through one,
# or a reply to a comment's reply through one, read from the account's
# notifications, comes back to the post.

# The reactions the fediverse's own vocabulary maps to: a Like is a like, and
# the emoji reactions Misskey and Pleroma send that have a counterpart here.
FEDIVERSE_REACTIONS = {"👍": "like", "👎": "dislike", "❤️": "love", "❤": "love", "😂": "laugh", "😮": "amazed", "😢": "sad", "😠": "angry"}

def replies_schema_create():
	"""The copies a comment was published as (decision 31): the comment, the
	account it went out through (empty for a copy another server made), the
	address, the network, the id there and its page, the id there of what it
	answers, so an edit answers the same place again, and, for a status a
	linked Mastodon account published, its id on the fediverse (uri), which
	the status's Note carries where its id there does not. A copy another
	server claims keeps when its check was booked and when it ran
	(schedule_reply_check). Beside them, the Notes that have reached an
	account naming a comment, by the Note's id, and the copies a check read,
	with the digest of the feed they name, who wrote them, by their id and
	their address (reply_claimed), the copy's own page (claim_page), and
	whether the copy named the comment and its feed (proven), which a copy
	confirmed by its words alone does not (reply_fold)."""
	mochi.db.execute("create table if not exists replies ( comment text not null, account text not null default '', address text not null, network text not null, remote text not null, url text not null default '', created integer not null, parent text not null default '', uri text not null default '', booked integer not null default 0, checked integer not null default 0, primary key ( comment, address ) )")
	mochi.db.execute("create index if not exists replies_remote on replies( remote )")
	columns = [c["name"] for c in mochi.db.table("replies")]
	if "parent" not in columns:
		mochi.db.execute("alter table replies add column parent text not null default ''")
	if "uri" not in columns:
		mochi.db.execute("alter table replies add column uri text not null default ''")
	for column in ["booked", "checked"]:
		if column not in columns:
			mochi.db.execute("alter table replies add column " + column + " integer not null default 0")
	mochi.db.execute("create table if not exists confirmations ( remote text not null, comment text not null, digest text not null default '', created integer not null, actor text not null default '', address text not null default '', url text not null default '', proven integer not null default 0, primary key ( remote, comment ) )")
	columns = [c["name"] for c in mochi.db.table("confirmations")]
	for column in ["actor", "address", "url"]:
		if column not in columns:
			mochi.db.execute("alter table confirmations add column " + column + " text not null default ''")
	if "proven" not in columns:
		mochi.db.execute("alter table confirmations add column proven integer not null default 0")
	mochi.db.execute("create index if not exists confirmations_comment on confirmations( comment )")
	mochi.db.execute("create index if not exists confirmations_created on confirmations( created )")
	mochi.db.execute("create index if not exists replies_uri on replies( uri )")

def replies_record(comment_id, account_id, entry):
	"""Keep a copy of a comment, answering whether it was kept: one an account
	of the user's made over whatever was kept for its address, and one
	another server claims, through no account, only where no account of the
	user's made one there, so a feed's owner naming a copy of the user's own
	comment never takes the place of the reply the user's account made, whose
	edits and deletion go by it (reply_update, reply_delete)."""
	if account_id:
		return mochi.db.execute("insert or replace into replies ( comment, account, address, network, remote, url, created, parent, uri ) values ( ?, ?, ?, ?, ?, ?, ?, ?, ? )",
			comment_id, account_id, entry["address"], entry["network"], entry["remote"], entry.get("url", ""), mochi.time.now(), entry.get("parent", ""), entry.get("uri", "")) > 0
	return mochi.db.execute("insert into replies ( comment, account, address, network, remote, url, created, parent, uri ) values ( ?, '', ?, ?, ?, ?, ?, ?, ? ) on conflict ( comment, address ) do update set network=excluded.network, remote=excluded.remote, url=excluded.url, created=excluded.created, parent=excluded.parent, uri=excluded.uri where replies.account=''",
		comment_id, entry["address"], entry["network"], entry["remote"], entry.get("url", ""), mochi.time.now(), entry.get("parent", ""), entry.get("uri", "")) > 0

def replies_store(comment_id, copies):
	"""Keep the copies a comment event carries, and answer them as the event
	carries them on."""
	kept = []
	if not listlike(copies):
		return kept
	for c in list(copies)[:copies_maximum]:
		if type(c) != "dict":
			continue
		address, network, remote, url = str(c.get("address", "")), str(c.get("network", "")), str(c.get("remote", "")), safe_link(str(c.get("url", "")))
		if not address or not remote or len(address) > 500 or len(remote) > 2000:
			continue
		entry = {"address": address, "network": network, "remote": remote, "url": claim_page(comment_id, remote, url)}
		if replies_record(comment_id, "", entry):
			kept.append(entry)
	return kept

def claim_page(comment_id, remote, url):
	"""The page kept for a copy of a comment a claim names: the copy's own, as
	it gave it on confirming the claim (reply_confirm, reply_check), where it
	has; the page the claim gives only until then, which counts for nothing on
	the feed's own server, where a claim counts only once confirmed, and on
	another's is the owner's word, who tells of a copy once confirmed."""
	seen = mochi.db.row("select url from confirmations where remote=? and comment=?", remote, comment_id)
	return seen["url"] if seen else url

def copy_page(page, id):
	"""A copy's own page as the copy gives it: its url, where that is a web
	address on the host its id is on, else its id."""
	if type(page) == "dict":
		page = page.get("href")
	page = safe_link(page) if type(page) == "string" and len(page) <= 2000 else ""
	return page if page and same_host(page, id) else id

def post_original(post):
	"""A post from a followed person on the fediverse (phase 17) as a reply
	answers it: its author and its id on their server. A copy of such a post
	is a boost of it, never what a reply answers. None for any other post."""
	if not post or not post.get("remote") or not post.get("author") or mochi.text.valid(post["author"], "entity") or post_record(post):
		return None
	return {"address": post["author"], "remote": post["remote"]}

def post_source(post_id):
	"""The account a post from another network came in through: the hosted
	account a person or a hashtag is followed through, or the linked account
	whose posts or timeline a source reads. Answers (account id, the
	source's guid for the post), or ("", "")."""
	row = mochi.db.row("select o.type, o.url, o.account, s.guid from source_posts s join sources o on o.id=s.source where s.post=?", post_id)
	if not row:
		return "", ""
	if row["type"] in ACCOUNT_SOURCE_TYPES:
		return str(row["url"] or ""), str(row["guid"] or "")
	return str(row["account"] or ""), str(row["guid"] or "")

def post_origin(post):
	"""Where a post from another network is, as a reply answers it: the
	original of a followed person's post on the fediverse or Bluesky, or of a
	post read through a linked account. None for any other post."""
	account, guid = post_source(post["id"])
	record = post_record(post)
	if record:
		return {"network": "bluesky", "remote": record["uri"], "url": "", "address": post.get("author", ""), "account": account}
	if post.get("remote") and post.get("author") and not mochi.text.valid(post["author"], "entity"):
		return {"network": "fediverse", "remote": post["remote"], "url": "", "address": post["author"], "account": account}
	# A status read through a linked Mastodon account keeps its id on the
	# fediverse as the source's guid for it.
	acc = publish_account(account) if account else None
	if acc and acc["type"] == "mastodon" and guid.startswith("http"):
		return {"network": "fediverse", "remote": guid, "url": "", "address": "", "account": account}
	return None

def reply_places(post_id, parent_id):
	"""Where a comment answers on other networks, in order (decision 31, as
	changed 2026-10-30). Under a comment, where that comment is: the one it
	came as from another network, or each reply it went out as; a comment
	that stayed on Mochi keeps its answers there too, since a thread is on the
	network from the point its root is. Else where the post is: the original
	of a post from another network, then each copy it went out as, a copy on
	the original's own network being a boost of it and never what a reply
	answers. Each place is {network, remote, url, address, account}: how the
	network holds it (fediverse, mastodon, bluesky), its id there and its
	page, whose it is, and the account here it came through or went out from,
	empty for one another server made."""
	if parent_id:
		parent = mochi.db.row("select * from comments where id=?", parent_id)
		if not parent:
			return []
		remote = str(parent.get("remote", "") or "")
		if remote and not mochi.text.valid(parent["subscriber"], "entity"):
			return [{"network": "bluesky" if remote.startswith("at://") else "fediverse", "remote": remote, "url": "", "address": parent["subscriber"], "account": str(parent.get("account", "") or "")}]
		# On a feed of the user's own, a copy the commenter's event claims is
		# the commenter's word alone, and could name anyone's Note: a reply
		# answers it only once its Note has confirmed it (reply_claimed). On
		# another's feed, the owner forwards only copies it has confirmed.
		mine = owned(parent["feed"])
		return [{"network": r["network"], "remote": r["remote"], "url": r.get("url", "") or "", "address": r["address"], "account": r.get("account", "") or "", "uri": r.get("uri", "") or ""}
			for r in mochi.db.rows("select * from replies where comment=? order by created", parent_id) if r["account"] or not mine or reply_claimed(r, parent)]
	post = mochi.db.row("select * from posts where id=?", post_id)
	if not post:
		return []
	places = []
	origin = post_origin(post)
	if origin:
		places.append(origin)
	for row in mochi.db.rows("select * from copies where post=? order by created", post_id):
		if origin and reply_network(row["network"]) == origin["network"]:
			continue
		places.append({"network": row["network"], "remote": row["remote"], "url": row.get("url", "") or "", "address": row["address"], "account": row.get("account", "") or ""})
	return places

def reply_network(network):
	"""The network an account or a copy is on, as a reply sees it: hosted
	fediverse and linked Mastodon accounts are both on the fediverse."""
	return "bluesky" if network == "bluesky" else "fediverse"

def reply_plan(post_id, parent_id, preferred="", writer="", answered=""):
	"""The replies a comment goes out as: one from each of the commenter's
	own accounts that holds a place the comment answers - the account the
	post came through or went out from, or the comment it answers came
	through - and for a place no account of theirs holds, one from their
	account on that network, the one named first, else their first there.
	A network with no account of theirs is not answered on. A comment an
	app wrote as one of the accounts, the writer, is that account's on its
	network: it answers the place its reply answered, given by its id there,
	else the place there it holds, else the first there, whichever account
	holds it. Answers [(account, place)], an account at most once."""
	places = reply_places(post_id, parent_id)
	if not places:
		return []
	mine = {}
	defaults = {}
	for acc in publish_accounts():
		mine[acc["id"]] = acc
		network = reply_network(acc["type"])
		if network not in defaults or acc["id"] == preferred:
			defaults[network] = acc
	target = answered
	if writer in mine and not target:
		network = reply_network(mine[writer]["type"])
		there = [p for p in places if reply_network(p["network"]) == network]
		held = [p for p in there if p["account"] == writer]
		if held or there:
			target = (held or there)[0]["remote"]
	plan = []
	used = {}
	for place in places:
		network = reply_network(place["network"])
		acc = mine.get(place["account"])
		if not acc or reply_network(acc["type"]) != network:
			acc = defaults.get(network)
		if target and place["remote"] == target and writer in mine and reply_network(mine[writer]["type"]) == network:
			acc = mine[writer]
		if not acc or acc["id"] in used:
			continue
		used[acc["id"]] = True
		plan.append((acc, place))
	return plan

def place_id(place):
	"""A place a reply answers by its id on the fediverse: a fediverse post's
	own; a status a linked Mastodon account made, by its uri where this
	server made it (linked_uri) or as another server's event gave it; and
	anything else by its page."""
	if place["network"] == "fediverse":
		return place["remote"]
	if place["network"] == "mastodon" and place.get("uri"):
		return place["uri"]
	if place["network"] == "mastodon" and place["remote"].startswith("http"):
		return place["remote"]
	return place.get("url", "")

def reply_note(acc, comment_id, place, body, feed):
	"""A comment as a hosted fediverse account's reply: a Note in reply to the
	place by its id on the fediverse - a status a linked account made by that
	id where it is known (linked_uri), and otherwise by its page - mentioning
	whose it is, naming the comment it is and the feed it
	is in, the feed as a digest (reply_digest). A Mochi server holding that
	feed's post or comment the Note answers gets the comment by the feed's
	own event, so it takes the Note as a copy of the comment and not as a
	second one; any other, as the original's server, one holding the post in
	another feed, or one whose account follows the commenter, takes it as a
	reply (fediverse_copy)."""
	target = place_id(place)
	if not target or not target.startswith("http"):
		return None
	note = {"type": "Note", "content": mochi.text.fediverse(fediverse_plain(body))["html"], "inReplyTo": target, "sensitive": False}
	if feed:
		note["mochi:comment"] = comment_id
		note["mochi:digest"] = reply_digest(feed, comment_id)
	found = mochi.account.resolve(place["address"]) if place.get("address") else None
	if found and found.get("id") and acc.get("url"):
		note["to"] = [FEDIVERSE_PUBLIC]
		note["cc"] = [acc["url"] + "/followers", found["id"]]
		note["tag"] = [{"type": "Mention", "name": found.get("address") or place["address"], "href": found["id"]}]
	return note

def mastodon_status(acc, reference):
	"""A status on the fediverse as a linked Mastodon account's server holds
	it, found by its id or its page: (its id there, its author's acct), or
	None where the server cannot find it."""
	if not reference.startswith("http"):
		return None
	answer = mochi.account.request(acc["id"], "GET", "v2/search", query={"q": reference, "resolve": "true", "type": "statuses", "limit": "1"})
	data = answer.get("data") if answer and type(answer.get("data")) == "dict" else {}
	statuses = data.get("statuses") if listlike(data.get("statuses")) else []
	if not statuses or type(statuses[0]) != "dict" or not statuses[0].get("id"):
		return None
	author = statuses[0].get("account") if type(statuses[0].get("account")) == "dict" else {}
	return str(statuses[0]["id"]), str(author.get("acct", "") or "")

def reply_status(acc, place, body):
	"""A comment as a linked Mastodon account's reply: a status in reply to
	the place by its id on the account's own server - one of its own copies
	as it holds it, anything else found there by its id on the fediverse -
	opening with whose it is, as the network's own composer does."""
	status, author = "", ""
	if place["network"] == "mastodon" and place.get("account") == acc["id"]:
		status = place["remote"]
	else:
		found = mastodon_status(acc, place_id(place))
		if not found:
			return None
		status, author = found
	if author and "@" not in author and acc.get("server"):
		author = author + "@" + acc["server"]
	text = body
	if author and author != acc.get("identifier", "").lstrip("@"):
		text = "@" + author + " " + body
	return {"status": publish_excerpt(text, mastodon_limits(acc)["characters"], "", False), "in_reply_to_id": status, "visibility": "public"}

def bluesky_reference(acc, uri):
	"""A Bluesky post as a record reference {uri, cid}, with the root of its
	thread, read through the account from the index; None when the index does
	not answer."""
	if development_standin().get("reference") == True:
		return {"reference": {"uri": uri, "cid": "bafyreihp2ptestreference"}, "root": {"uri": uri, "cid": "bafyreihp2ptestreference"}}
	answer = mochi.account.request(acc["id"], "GET", "app.bsky.feed.getPosts", query={"uris": uri})
	data = answer.get("data") if answer and type(answer.get("data")) == "dict" else {}
	posts = data.get("posts") if listlike(data.get("posts")) else []
	if not posts or type(posts[0]) != "dict" or not posts[0].get("cid"):
		return None
	post = posts[0]
	reference = {"uri": str(post.get("uri", uri)), "cid": str(post["cid"])}
	record = post.get("record") if type(post.get("record")) == "dict" else {}
	reply = record.get("reply") if type(record.get("reply")) == "dict" else {}
	root = reply.get("root") if type(reply.get("root")) == "dict" else None
	if root and root.get("uri") and root.get("cid"):
		return {"reference": reference, "root": {"uri": str(root["uri"]), "cid": str(root["cid"])}}
	return {"reference": reference, "root": reference}

def reply_record(acc, comment_id, place, body, feed):
	"""A comment as a Bluesky account's reply, hosted or linked (phase 19): a
	post record in reply to the place, with the thread's root as the network
	wants it, naming the comment it is and the feed it is in as a Note does
	(reply_note), so the feed's owner can tell it for the comment's copy
	(reply_check)."""
	if place["network"] != "bluesky" or not str(place["remote"]).startswith("at://"):
		return None
	found = bluesky_reference(acc, place["remote"])
	if not found:
		return None
	text = publish_excerpt(body, BLUESKY_CHARACTERS, "", False)
	record = {"$type": "app.bsky.feed.post", "text": text, "reply": {"root": found["root"], "parent": found["reference"]}}
	facets = bluesky_facets(text)
	if facets:
		record["facets"] = facets
	if feed:
		record["mochi:comment"] = comment_id
		record["mochi:digest"] = reply_digest(feed, comment_id)
	return record

def reply_object(acc, comment_id, place, body, feed):
	"""A comment of the feed as the reply an account publishes to a place, in
	the account's own form, or None where the account cannot answer it."""
	if acc["type"] == "bluesky":
		return reply_record(acc, comment_id, place, body, feed)
	if acc["type"] == "mastodon":
		return reply_status(acc, place, body)
	if hosted_fediverse(acc):
		return reply_note(acc, comment_id, place, body, feed)
	return None

def reply_made(acc, comment, body):
	"""The reply a comment went out as from an account, made again where it
	answers: for an edit, and for the network to fetch it by its id. None
	where that place is gone. A reply kept before replies kept what they
	answer is placed as the plan has it."""
	row = mochi.db.row("select parent from replies where comment=? and account=?", comment["id"], acc["id"])
	answered = str(row["parent"] or "") if row else ""
	post = mochi.db.row("select feed from posts where id=?", comment["post"])
	feed = post["feed"] if post else ""
	if answered:
		for place in reply_places(comment["post"], comment.get("parent", "") or ""):
			if place["remote"] == answered:
				return reply_object(acc, comment["id"], place, body, feed)
		return None
	for chosen, place in reply_plan(comment["post"], comment.get("parent", "") or "", acc["id"]):
		if chosen["id"] == acc["id"]:
			return reply_object(acc, comment["id"], place, body, feed)
	return None

def reply_publish(post_id, parent_id, comment_id, body, preferred="", made=None, writer=""):
	"""Publish a comment wherever the post, or the comment it answers, is on
	another network (decision 31, as changed 2026-10-30): a reply from each
	account the plan names, the account named first where the plan leaves
	the choice, and the writer, the account an app wrote the comment as,
	answering on its network. A reply the commenter already made there, as a
	Bluesky app writes one, is recorded and not made again, its account the
	writer of the place it answers (its parent). Answers the copies, for the
	comment's event."""
	entries = []
	done = {}
	answered = ""
	for entry in made or []:
		replies_record(comment_id, entry["account"], entry)
		done[entry["account"]] = True
		writer, answered = entry["account"], entry.get("parent", "")
		entries.append({"address": entry["address"], "network": entry["network"], "remote": entry["remote"], "url": entry.get("url", "")})
	post = mochi.db.row("select feed from posts where id=?", post_id)
	feed = post["feed"] if post else ""
	for acc, place in reply_plan(post_id, parent_id, preferred, writer, answered):
		if acc["id"] in done:
			continue
		object = reply_object(acc, comment_id, place, body, feed)
		if not object:
			mochi.log.info("Feeds comment %s: %s cannot answer %s", comment_id, acc.get("identifier", acc["id"]), place["remote"])
			continue
		result = mochi.account.object.create(acc["id"], object, key="reply|" + comment_id + "|" + acc["id"])
		if not result or not result.get("id"):
			mochi.log.warn("Feeds could not publish comment %s from %s", comment_id, acc.get("identifier", acc["id"]))
			continue
		entry = {"address": acc.get("identifier", ""), "network": acc["type"], "remote": str(result["id"]), "url": str(result.get("url", "") or "")}
		# A status a linked Mastodon account published is kept here by its id
		# on the account's server, which its edits and deletion go by, and by
		# its id on the fediverse, the one the status's Note carries: here as
		# its uri and in the comment's event as its id, so this server and
		# every one holding the comment know that Note for a copy of it
		# (fediverse_created).
		uri = linked_uri(acc, result) if acc["type"] == "mastodon" else ""
		replies_record(comment_id, acc["id"], dict(entry, parent=place["remote"], uri=uri))
		if uri:
			entry = dict(entry, remote=uri)
		entries.append(entry)
	return entries

def linked_uri(acc, result):
	"""A status's id on the fediverse as the linked account's server answered
	its making (reply_publish), where it is on that server: any other, the
	server naming an object not its own, is passed over, so it cannot make
	this server announce another's object as the comment's copy."""
	data = result.get("data") if type(result.get("data")) == "dict" else {}
	uri = data.get("uri")
	if type(uri) != "string" or not uri.startswith("http") or len(uri) > 2000:
		return ""
	server = str(acc.get("server", "") or "")
	if server and "://" not in server:
		server = "https://" + server
	for home in (server, str(acc.get("url", "") or "")):
		if home and same_host(uri, home):
			return uri
	return ""

def reply_update(comment_id, body):
	"""An edit of a comment follows the replies it went out as."""
	rows = mochi.db.rows("select account, remote from replies where comment=? and account!=''", comment_id)
	if not rows:
		return
	comment = mochi.db.row("select id, post, parent from comments where id=?", comment_id)
	if not comment:
		return
	for r in rows:
		acc = publish_account(r["account"])
		if not acc:
			continue
		object = reply_made(acc, comment, body)
		if object:
			mochi.account.object.update(r["account"], r["remote"], object)

def reply_delete(comment_id):
	"""A deleted comment withdraws the replies it went out as."""
	for r in mochi.db.rows("select account, remote from replies where comment=? and account!=''", comment_id):
		if publish_account(r["account"]):
			mochi.account.object.delete(r["account"], r["remote"])
	mochi.db.execute("delete from replies where comment=?", comment_id)
	mochi.db.execute("delete from confirmations where comment=?", comment_id)

# === What arrives ===

def object_id_of(value):
	"""An object's id: the string it is, or the id of the object given, where
	that is a string."""
	if type(value) == "string":
		return value
	if type(value) == "dict" and type(value.get("id")) == "string":
		return value["id"]
	return ""

# A host named in plain letters, digits, hyphens and dots, with any port.
HOST_PLAIN = "^[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*\\.?(:[0-9]{1,5})?$"

def same_host(a, b):
	"""Whether two ids are on one host, whatever the case of its letters A
	to Z. Any other letter is compared as written, since folding its case can
	make one host of two: İ folds to a plain i, though İvy.example and
	ivy.example are different domains."""
	parts_a, parts_b = a.split("/"), b.split("/")
	if len(parts_a) < 3 or len(parts_b) < 3 or not parts_a[2]:
		return False
	return fold(parts_a[2]) == fold(parts_b[2])

# The letters A to Z, each with its lower case.
FOLDS = {letter: letter.lower() for letter in "ABCDEFGHIJKLMNOPQRSTUVWXYZ".elems()}

def fold(text):
	"""A text with its letters A to Z in lower case and every other character
	as written."""
	return "".join([FOLDS.get(c, c) for c in text.elems()])

def fediverse_readable(id):
	"""Whether an id is one mochi.account.object.read reads: a web address of
	the fediverse's on a host named in plain letters, digits, hyphens and
	dots. Any other the read refuses with an error, which would end the whole
	batch of activities the id came in."""
	if not mochi.text.valid(id, "author") or not (id.startswith("https://") or id.startswith("http://")):
		return False
	return mochi.text.valid(id.split("/")[2], HOST_PLAIN)

def account_person(actor):
	"""What to show for a person on the fediverse, by their id: the name, the
	page and the address from the lookup core caches."""
	found = mochi.account.resolve(actor) or {}
	name = str(found.get("name") or found.get("address") or found.get("username") or "")
	if not name:
		name = actor.split("/")[-1] or actor
	return {"name": name[:100], "page": safe_link(str(found.get("url", "") or "")), "address": str(found.get("address", "") or ""), "avatar": safe_link(str(found.get("avatar", "") or ""))}

def account_notify(acc, label, name, body, url, event, **values):
	"""A notification about the account to the bell, under the accounts topic;
	values fill the label beside the name."""
	mochi.service.call("notifications", "send", "account", acc["id"], mochi.app.label(label, name=name, **values), body, notification_link(url),
		mochi.app.label("notifications.topic.account"), event="account:" + event)

# The characters a query value carries as they are; every other byte is
# percent-encoded.
UNRESERVED = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
HEX = "0123456789ABCDEF"

def notification_link(url):
	"""Where a notification about something on another network opens. The bell
	opens only links within Mochi, so a post or person elsewhere opens in Find,
	which shows it with Follow. A link within Mochi stays as it is."""
	if url.startswith("/"):
		return url
	if not safe_link(url):
		return ""
	value = ""
	for byte in url.elem_ords():
		character = chr(byte)
		if byte < 128 and character in UNRESERVED:
			value += character
		else:
			value += "%" + HEX[byte // 16] + HEX[byte % 16]
	return "/feeds/find?link=" + value

def fediverse_time(value):
	"""A time the network gives, or now when it is missing or unreasonable."""
	parsed = mochi.time.parse(str(value or ""))
	now = mochi.time.now()
	if not parsed or parsed > now + 300 or parsed < now - 315360000:
		return now
	return parsed

def fediverse_target(account_id, object_id):
	"""What an object id names of ours: ("post", post) for a copy the account
	published, ("comment", comment) for a comment held - one of ours by the
	reply it went out as, by its id there or, for a status made through a
	linked Mastodon account, by its id on the fediverse (reply_publish), or
	one from another network by its own id. The account's own replies come
	first, and a reply no account of the user's made, or a comment from
	another network, counts only on a feed of the user's own: a feed the user
	subscribes to is its owner's to fill, whose events could name any id. A
	reply a comment's event claims counts only where its Note names the
	comment (reply_claimed)."""
	if not object_id:
		return None, None
	row = mochi.db.row("select post from copies where account=? and remote=?", account_id, object_id)
	if row:
		post = mochi.db.row("select * from posts where id=?", row["post"])
		if post:
			return "post", post
	reply = mochi.db.row("select comment from replies where account=? and (remote=? or uri=?)", account_id, object_id, object_id)
	comment = mochi.db.row("select * from comments where id=?", reply["comment"]) if reply else None
	if comment:
		return "comment", comment
	for comment in mochi.db.rows("select * from comments where remote=?", object_id):
		if comment.get("account") == account_id or owned(comment["feed"]):
			return "comment", comment
	for reply in mochi.db.rows("select comment, account, address, remote from replies where remote=? or uri=?", object_id, object_id):
		comment = mochi.db.row("select * from comments where id=?", reply["comment"])
		if comment and (reply["account"] or owned(comment["feed"]) and reply_claimed(reply, comment)):
			return "comment", comment
	return None, None

def reply_claimed(reply, comment):
	"""Whether a reply a comment's event claims as the comment's copy on
	another network is that: the claim is the commenter's word alone, and
	could name anyone's Note under anyone's address, so it counts once the
	copy itself has confirmed it, for the comment's own feed and under the
	address of whoever wrote it: a Note reaching the account from its writer
	naming the comment and the feed (reply_note), as a hosted account's copy
	does, whichever came first (reply_confirm), or the copy as a check read
	it from its network (schedule_reply_check). Nothing is read from the
	network here: a reaction naming a claimed Note would have the server
	fetch whatever the commenter claimed, from inside the handler."""
	seen = mochi.db.row("select digest, actor, address from confirmations where remote=? and comment=?", reply["remote"], reply["comment"])
	return seen != None and seen["digest"] == reply_digest(comment["feed"], comment["id"]) and reply_names(reply.get("address", ""), seen["actor"], seen["address"])

def reply_names(address, actor, named):
	"""Whether a claim's address names the person a copy is by: their id
	itself, or the address their network gives them (named), with or without
	its leading @ and whatever the case of its letters A to Z."""
	if not address or not actor:
		return False
	if address == actor:
		return True
	return bool(named) and fold(address.lstrip("@")) == fold(named.lstrip("@"))

def reply_named(note):
	"""The comment a Note names (reply_note) and the digest of its feed, or
	None for a Note naming none, or naming one past what a comment's id and a
	digest can be."""
	comment = note.get("mochi:comment")
	digest = note.get("mochi:digest")
	if type(comment) != "string" or not comment or len(comment) > 100 or type(digest) != "string" or len(digest) != 64:
		return None
	return comment, digest

# How long a Note's confirmation waits for the claim of a comment it names.
CONFIRMATION_WAIT = 86400

def reply_confirm(note, actor):
	"""Keep that a Note from its writer names a comment of a feed of the
	user's own (reply_note), with who wrote it, by their id and their
	address: the half of a claim (reply_claimed) the commenter cannot make,
	the other being the comment's event naming the Note under its writer's
	address. Neither alone ties the Note to the comment: any server could
	name any comment, and any Note. A claim made already is then told to the
	feed's subscribers (reply_vouch); one no claim names within a day is let
	go."""
	remote = object_id_of(note)
	named = reply_named(note)
	if not remote or len(remote) > 2000 or not named:
		return
	comment, digest = named
	# Kept already, by its writer under the address their network gives them,
	# as a Note naming the comment, it is the same Note again. One kept with
	# no address, as a lookup that failed left it, is kept again, and told
	# again, only where something kept changes, such as the address a lookup
	# now gives: a Note delivered again while the lookup still fails would
	# otherwise tell the subscribers of its copy each time.
	seen = mochi.db.row("select digest, actor, address, url, proven from confirmations where remote=? and comment=?", remote, comment)
	if seen and seen["actor"] == actor and seen["address"] and seen["proven"]:
		return
	feed = ""
	for f in mochi.db.rows("select id from feeds") or []:
		if reply_digest(f["id"], comment) == digest and owned(f["id"]):
			feed = f["id"]
			break
	if not feed:
		return
	now = mochi.time.now()
	mochi.db.execute("delete from confirmations where rowid in (select c.rowid from confirmations c where c.created<? and not exists (select 1 from replies r where r.comment=c.comment and r.remote=c.remote) limit 100)", now - CONFIRMATION_WAIT)
	person = mochi.account.resolve(actor) or {}
	address = str(person.get("address", "") or "")
	page = copy_page(note.get("url"), remote)
	if seen and seen["digest"] == digest and seen["actor"] == actor and seen["address"] == address and seen["url"] == page and seen["proven"]:
		return
	confirmation_keep(remote, comment, digest, actor, address, page, True)
	reply_vouch(feed, comment, remote)

def confirmation_keep(remote, comment_id, digest, actor, address, page, proven):
	"""Keep that a copy confirms the comment it names, with who wrote it and
	its own page, which then stands for the page of every claim naming it
	(claim_page), in place of what the claim gave. What the copy says now
	replaces what was kept of it, such as an address a lookup that failed
	left empty, which would otherwise keep any claim under the address from
	counting: every caller speaks for the copy's own host - a Note signed by
	its writer, its id on their host (reply_confirm, reply_arrived), or the
	copy as its network gives it (reply_check) - which says who wrote it
	however often it is asked, so a later word is as good as the first, and
	a claim still counts only under the address of whoever that host says
	wrote it (reply_claimed). Whether the copy named the comment and its
	feed (proven) is kept with it, as only that shows the claim's commenter
	wrote the copy: one confirmed by its words alone may be anyone's copy of
	them (reply_fold). When it was first kept stands, for the copy no claim
	names to be let go by."""
	mochi.db.execute("insert into confirmations (remote, comment, digest, created, actor, address, url, proven) values (?, ?, ?, ?, ?, ?, ?, ?) on conflict ( remote, comment ) do update set digest=excluded.digest, actor=excluded.actor, address=excluded.address, url=excluded.url, proven=excluded.proven", remote, comment_id, digest, mochi.time.now(), actor, address, page, 1 if proven else 0)
	mochi.db.execute("update replies set url=? where comment=? and remote=? and account=''", claim_page(comment_id, remote, page), comment_id, remote)

def reply_vouch(feed_id, comment_id, remote):
	"""Tell a feed's subscribers of the copies of a comment claimed as an id
	that the copy has confirmed (reply_claimed): the owner holds a claimed
	copy back until then (event_comment_add), and speaks for it once it is
	confirmed. The commenter's own server keeps it already, by its own
	account. A comment the copy was taken as before then is folded into
	the comment first (reply_fold)."""
	comment = mochi.db.row("select id, feed, post, parent, subscriber from comments where id=? and feed=?", comment_id, feed_id)
	if not comment:
		return
	copies = [{"address": r["address"], "network": r["network"], "remote": r["remote"], "url": r["url"]}
		for r in mochi.db.rows("select comment, address, network, remote, url from replies where comment=? and remote=? and account=''", comment_id, remote) if reply_claimed(r, comment)]
	if copies:
		reply_fold(comment, remote)
		broadcast_event(feed_id, "comment/copies", {"comment": comment_id, "post": comment["post"], "copies": copies}, comment["subscriber"])

def reply_fold(comment, remote):
	"""Fold into a comment on a feed of the user's own the comment from
	another network that the copy its claim names, now confirmed, was taken
	as before then (fediverse_created, linked_comment): the copy's own id on
	the comment's post, by whoever the confirmation says wrote it. What
	answers it moves under the comment, here and for the subscribers
	(event_comment_move), its reactions and the likes the user's accounts
	sent of it pass to the comment, keeping one of each person's where both
	hold one, and it is removed, as the comment is the copy's. Only where
	the copy named this comment and its feed (proven): one confirmed by
	saying what the comment says shows only that the words match, and anyone
	could comment with another's words to have that person's reply removed,
	with its answers and its likes passed to them. Such a copy is told as the
	comment's all the same (reply_vouch), and the comment it was taken as
	stays."""
	if not owned(comment["feed"]):
		return
	seen = mochi.db.row("select actor, proven from confirmations where remote=? and comment=?", remote, comment["id"])
	if not seen or not seen["actor"] or not seen["proven"]:
		return
	for taken in mochi.db.rows("select id, post from comments where feed=? and post=? and remote=? and subscriber=? and account!='' and id!=?", comment["feed"], comment["post"], remote, seen["actor"], comment["id"]):
		# A copy the comment answers, however deeply, holds the comment
		# itself, which nothing may be moved under.
		if comment_under(comment["id"], taken["id"]):
			continue
		children = [row["id"] for row in mochi.db.rows("select id from comments where parent=?", taken["id"])]
		mochi.db.execute("update comments set parent=? where parent=?", comment["id"], taken["id"])
		for child in children:
			mochi.db.commit.fire("comments", "update", child)
		moved = mochi.db.rows("select subscriber, name, reaction from reactions where comment=? and subscriber not in (select subscriber from reactions where comment=?)", taken["id"], comment["id"])
		mochi.db.execute("update or ignore reactions set comment=? where comment=?", comment["id"], taken["id"])
		mochi.db.execute("update or ignore likes set object=? where object=?", comment["id"], taken["id"])
		mochi.db.execute("delete from likes where object=?", taken["id"])
		delete_comment_tree(taken["id"])
		for child in children:
			broadcast_event(comment["feed"], "comment/move", {"comment": child, "post": comment["post"], "parent": comment["id"]}, "")
		broadcast_event(comment["feed"], "comment/delete", {"comment": taken["id"], "post": comment["post"]}, "")
		broadcast_websocket(comment["feed"], {"type": "comment/delete", "feed": comment["feed"], "post": comment["post"], "comment": taken["id"], "sender": seen["actor"]})
		for r in moved:
			broadcast_event(comment["feed"], "comment/react", {"feed": comment["feed"], "post": comment["post"], "comment": comment["id"], "subscriber": r["subscriber"], "name": r["name"], "reaction": r["reaction"]}, "")
		set_post_updated(comment["post"])
		set_feed_updated(comment["feed"])
		mochi.log.info("Feeds folded comment %s into comment %s, whose copy %s it was", taken["id"], comment["id"], remote)

# How long after a claim is kept that its copy is read from its network,
# where no Note has confirmed it by then (schedule_reply_check); how long
# after its booking a claim's checks may run, read again while a read settles
# nothing, before they are given up and it no longer counts against its
# commenter; and how many checks one commenter's claims may hold waiting at
# once.
CHECK_DELAY = 60
CHECK_WAIT = 900
CHECKS_MAXIMUM = 10

def reply_book(comment_id, commenter, claims):
	"""Book a check (schedule_reply_check) of each claim of a comment on a
	feed of the user's own that no copy has confirmed, which a Note reaching
	the account never confirms where the post went out through a linked
	account, where the comment answers someone else's comment, and for any
	claim on Bluesky: once a claim, only where an account of the user's reads
	the network it is on, and while the commenter's claims hold fewer than
	CHECKS_MAXIMUM checks waiting, as any commenter could claim copies
	anywhere for this server to read."""
	readers = {}
	now = mochi.time.now()
	for c in claims:
		network = reply_network(c["network"])
		if network not in readers:
			readers[network] = reply_reader(network)
		if not readers[network] or not reply_readable(network, c["remote"]):
			continue
		waiting = mochi.db.row("select count(*) as count from replies r join comments c on c.id=r.comment where c.subscriber=? and r.account='' and r.checked=0 and r.booked>?", commenter, now - development("checks/wait", CHECK_WAIT))
		if waiting and waiting["count"] >= development("checks/maximum", CHECKS_MAXIMUM):
			mochi.log.info("Feeds not checking the claims of comment %s: %s has %d checks waiting", comment_id, commenter, waiting["count"])
			return
		if mochi.db.execute("update replies set booked=? where comment=? and address=? and account='' and booked=0", now, comment_id, c["address"]):
			mochi.schedule.after("schedule_reply_check", {"comment": comment_id, "address": c["address"]}, development("checks/delay", CHECK_DELAY))

def reply_reader(network, places=[], marked=False):
	"""The account of the user's a copy on a network is read through. A
	Note naming its comment (marked), as a hosted account's reply does, is
	read through a hosted account, which reads it as its server gives it,
	with what it names. Any other through the account holding the first of
	the places the comment answers there that an account of the user's
	holds, whose own ids there the copy then answers by (reply_answers);
	where none does, on Bluesky a Bluesky account, and on the fediverse a
	hosted account, else a linked Mastodon account, which finds it through
	its own server. None where the user has none."""
	accounts = publish_accounts()
	if network == "bluesky":
		found = [acc for acc in accounts if acc["type"] == "bluesky"]
	else:
		hosted = [acc for acc in accounts if hosted_fediverse(acc)]
		if marked and hosted:
			return hosted[0]
		found = hosted + [acc for acc in accounts if acc["type"] == "mastodon"]
	for place in places:
		if reply_network(place["network"]) != network:
			continue
		for acc in found:
			if acc["id"] == place.get("account"):
				return acc
	return found[0] if found else None

def reply_readable(network, remote):
	"""Whether a claimed copy's id is one its network's reader reads: a post
	record on Bluesky, a web address on a plainly named host on the
	fediverse."""
	if network == "bluesky":
		parts = remote.split("/")
		return len(parts) == 5 and parts[0] == "at:" and parts[3] == "app.bsky.feed.post"
	return fediverse_readable(remote)

def schedule_reply_check(e):
	"""A claim no copy has confirmed, booked by reply_book: the copy it names
	is read from its network, here and never in a handler of what arrives,
	and confirms the claim where it is by the person the claim's address
	names, answers what the comment answers as this server holds it, and
	names this comment, and its feed where it names one, or, as a Bluesky
	post or a linked Mastodon account's status naming none may, says what
	the comment says (reply_check). A confirmed claim keeps the copy's own
	page, and is then told to the feed's subscribers (reply_vouch).
	A claim is marked checked once a check settles it: confirmed, or the
	copy read and found not to bear it out. Each check first books the next,
	after as long again as the claim has waited, where that falls within
	CHECK_WAIT of the claim's booking, so a read that fails, even one that
	ends the check, leaves the claim to be read again; a check that settles
	the claim lets its next go. The claim counts as waiting against its
	commenter's checks (reply_book) for as long as it may be read again. A
	check that waited past CHECK_WAIT is given up."""
	if e.source != "schedule":
		return
	comment_id = str(e.data.get("comment", "") or "")
	address = str(e.data.get("address", "") or "")
	claim = mochi.db.row("select * from replies where comment=? and address=? and account=''", comment_id, address)
	now = mochi.time.now()
	wait = development("checks/wait", CHECK_WAIT)
	if not claim or claim["checked"] or claim["booked"] < now - wait:
		return
	comment = mochi.db.row("select * from comments where id=?", comment_id)
	if comment and owned(comment["feed"]) and not reply_claimed(claim, comment):
		delay = max(development("checks/delay", CHECK_DELAY), now - claim["booked"])
		after = None
		if now + delay <= claim["booked"] + wait:
			after = mochi.schedule.after("schedule_reply_check", {"comment": comment_id, "address": address}, delay)
		if not reply_check(claim, comment):
			return
		if after:
			after.cancel()
	mochi.db.execute("update replies set checked=? where comment=? and address=? and account=''", mochi.time.now(), comment_id, address)

def reply_check(claim, comment):
	"""Read a claimed copy and confirm the claim where the copy bears it out
	(schedule_reply_check, reply_bears), read through the account the copy
	is best read by (reply_reader). Answers whether that settled the claim:
	confirmed, or the copy read and found not to bear it out. A copy not
	read, through no account or from a network that did not give it, settles
	nothing, nor does one whose writer's address its network did not give
	where all else bears the claim out, since the address may yet name them."""
	network = reply_network(claim["network"])
	if not reply_readable(network, claim["remote"]):
		return True
	places = reply_places(comment["post"], comment.get("parent", "") or "")
	acc = reply_reader(network, places, claim["network"] == "fediverse")
	if not acc:
		mochi.log.info("Feeds has no account to read the copy %s claimed for comment %s through", claim["remote"], comment["id"])
		return False
	if network == "bluesky":
		copy = bluesky_read(acc, claim["remote"])
	elif hosted_fediverse(acc):
		copy = fediverse_read(acc, claim["remote"])
	else:
		copy = mastodon_read(acc, claim["remote"])
	if not copy:
		mochi.log.info("Feeds could not read the copy %s claimed for comment %s", claim["remote"], comment["id"])
		return False
	if not copy["address"] and claim["address"] != copy["author"]:
		if not reply_bears(claim, comment, dict(copy, address=claim["address"]), places, True):
			return True
		mochi.log.info("Feeds not yet confirming the copy %s claimed for comment %s: no address was given for %s", claim["remote"], comment["id"], copy["author"])
		return False
	if not reply_bears(claim, comment, copy, places, True):
		return True
	confirmation_keep(claim["remote"], comment["id"], reply_digest(comment["feed"], comment["id"]), copy["author"], copy["address"], copy["url"], reply_proves(copy, comment))
	reply_vouch(comment["feed"], comment["id"], claim["remote"])
	return True

def reply_proves(copy, comment):
	"""Whether a copy bearing out a claim (reply_bears) names the comment and
	the digest of its feed, as only a copy the commenter's own server made
	does, rather than saying what the comment says alone (reply_said)."""
	return copy["comment"] == comment["id"] and copy["digest"] == reply_digest(comment["feed"], comment["id"])

def reply_bears(claim, comment, copy, places, resolve):
	"""Whether a claimed copy, as read from its network (reply_check) or as
	it arrived (reply_arrived), bears out the claim: it is by the person the
	claim's address names, answers one of the places the comment answers
	(reply_answers, looking places up only where resolve allows), and names
	this comment and its feed, or, naming none, says what the comment says
	(reply_said). A copy may name none where the claim is of a status a
	linked Mastodon account made, which carries no field of ours, or of a
	Bluesky post an app wrote, and where it was read through a Mastodon
	account's server, which shows no field of ours whatever the copy names;
	a Note this server's peers make, read as it is, names its comment
	always. Says why where it does not."""
	if copy["comment"] == None and copy["digest"] == None:
		if claim["network"] not in ("mastodon", "bluesky") and not copy["local"]:
			mochi.log.info("Feeds not confirming the copy %s claimed for comment %s: it names no comment", claim["remote"], comment["id"])
			return False
		if not reply_said(copy["text"], comment["body"] or ""):
			mochi.log.info("Feeds not confirming the copy %s claimed for comment %s: it says something else", claim["remote"], comment["id"])
			return False
	elif copy["comment"] != comment["id"] or copy["digest"] != None and copy["digest"] != reply_digest(comment["feed"], comment["id"]):
		mochi.log.info("Feeds not confirming the copy %s claimed for comment %s: it does not name the comment and its feed", claim["remote"], comment["id"])
		return False
	if not reply_names(claim["address"], copy["author"], copy["address"]):
		mochi.log.info("Feeds not confirming the copy %s claimed for comment %s: it is by %s, not %s", claim["remote"], comment["id"], copy["author"], claim["address"])
		return False
	if not reply_answers(copy, places, resolve):
		mochi.log.info("Feeds not confirming the copy %s claimed for comment %s: it answers something else", claim["remote"], comment["id"])
		return False
	return True

# How many claims naming a copy its arrival is tested against, the latest
# first: any commenter could claim any copy, as often as it comments.
ARRIVALS_TESTED = 10

def reply_arrived(remote, made):
	"""A copy arriving that an unconfirmed claim of a comment on a feed of
	the user's own names, before the claim's check has confirmed it: a Note
	delivered to a hosted account, signed by its writer with its id on
	their host (fediverse_created), or a reply read from a linked account's
	notifications (linked_comment). It is tested as the check would test it
	(reply_bears), as it came: nothing is read from the network for it but
	its writer's address, and no place is looked up. One bearing a claim
	out confirms it, kept as the check would keep it, and is that comment's
	copy rather than a comment of its own.
	made makes the copy, so a Note no claim names costs no lookup of its
	writer. Answers whether it confirmed a claim."""
	if not remote:
		return False
	confirmed = False
	copy = None
	for claim in mochi.db.rows("select * from replies where (remote=? or uri=?) and account='' order by created desc limit ?", remote, remote, ARRIVALS_TESTED):
		comment = mochi.db.row("select * from comments where id=?", claim["comment"])
		if not comment or not owned(comment["feed"]) or reply_claimed(claim, comment):
			continue
		if copy == None:
			copy = made() or {}
		if not copy:
			return False
		if not reply_bears(claim, comment, copy, reply_places(comment["post"], comment.get("parent", "") or ""), False):
			continue
		confirmation_keep(claim["remote"], comment["id"], reply_digest(comment["feed"], comment["id"]), copy["author"], copy["address"], copy["url"], reply_proves(copy, comment))
		reply_vouch(comment["feed"], comment["id"], claim["remote"])
		confirmed = True
	return confirmed

# The characters that may open a word ahead of a mention (reply_words), and
# the mark that ends a text cut to a network's limit (publish_excerpt).
MENTION_OPENERS = "([{<\"'"
ELLIPSIS = "…"

def reply_words(text):
	"""Text as the words a copy's check compares (reply_said): each run of
	whitespace one space, and every mention left out, since a network shows a
	mention of a person on another server by their name alone, and a reply
	opens by naming whose post it answers (reply_status)."""
	return " ".join([w for w in text.split() if not w.lstrip(MENTION_OPENERS).startswith("@")])

def reply_said(text, body):
	"""Whether a copy naming no comment says what the comment says, which
	then nothing but its text can show (reply_check): the copy's text as
	plain text, the comment's as written. The copy
	says it word for word, or, cut to its server's limit (publish_excerpt),
	says the comment's start and ends with an ellipsis. A comment with no
	words is said by nothing, as any status of mentions alone would say it."""
	said = " ".join(text.split())
	cut = said.endswith(ELLIPSIS)
	if cut:
		said = said[:len(said) - len(ELLIPSIS)]
	words = reply_words(said)
	whole = reply_words(body)
	if not whole:
		return False
	if not cut:
		return words == whole
	return words != "" and len(words) < len(whole) and whole.startswith(words)

def reply_answers(copy, places, resolve):
	"""Whether a copy answers one of the places its comment answers, by an
	id this server holds the place by: its id there, its id on the fediverse
	or its page. A status a linked Mastodon account found (local) answers by
	an id on that account's server: a place the account holds by the id it
	holds it by, and, where resolve allows, any other on the fediverse - the
	original of a post, a copy another account made - by the id the
	account's server finds it by (mastodon_status), each looked up once."""
	answered = [a for a in copy["answers"] if a]
	if not answered:
		return False
	for place in places:
		if copy["local"]:
			ids = [place["remote"]] if place["network"] == "mastodon" and place.get("account") == copy["account"] else []
		else:
			ids = [place["remote"], place_id(place), place.get("uri", ""), place.get("url", "")]
		for id in ids:
			if id and id in answered:
				return True
	if not copy["local"] or not resolve:
		return False
	looked = {}
	for place in places:
		if reply_network(place["network"]) != "fediverse" or place["network"] == "mastodon" and place.get("account") == copy["account"]:
			continue
		reference = place_id(place)
		if not reference or reference in looked:
			continue
		looked[reference] = True
		found = mastodon_status({"id": copy["account"]}, reference)
		if found and found[0] in answered:
			return True
	return False

def fediverse_read(acc, remote):
	"""A copy on the fediverse as its server gives it to a hosted account
	(note_copy). None where the server does not give it, or gives it as
	another host's."""
	note = mochi.account.object.read(acc["id"], remote)
	if type(note) != "dict" or object_id_of(note) != remote:
		return None
	author = object_author(note.get("attributedTo"))
	if not author or not mochi.text.valid(author, "author") or not same_host(remote, author):
		return None
	return note_copy(acc, note, author)

def note_copy(acc, note, author):
	"""A Note as a copy a claim names (reply_bears), its author being who
	wrote it on the host its id is on: who that is, by their id and address,
	the id of what it answers, the comment it names, None where it names
	none, which then confirms no claim but a linked Mastodon account's
	status saying what the comment says: a reply someone else wrote, in
	reply to the post and naming no comment, is not a comment's copy because
	a commenter claims it under its writer's address. The feed it names,
	None where it names none, as a Note from before replies named their
	feed does. What it says as plain text, and its own page (copy_page)."""
	remote = object_id_of(note)
	person = mochi.account.resolve(author) or {}
	marked = "mochi:comment" in note or "mochi:digest" in note
	return {"author": author, "address": str(person.get("address", "") or ""), "answers": [object_id_of(note.get("inReplyTo"))],
		"local": False, "account": acc["id"], "comment": note.get("mochi:comment") if marked else None, "digest": note.get("mochi:digest"),
		"text": copy_text(note.get("content")), "url": copy_page(note.get("url"), remote)}

def copy_text(content):
	"""A copy's HTML as plain text, with a quote written &#34;, as some
	servers write it, read too."""
	return strip_html(content).replace("&#34;", "\"") if type(content) == "string" else ""

def mastodon_read(acc, remote):
	"""A copy on the fediverse as a linked Mastodon account's server finds it
	by its id (status_copy). None where the server does not find it."""
	answer = mochi.account.request(acc["id"], "GET", "v2/search", query={"q": remote, "resolve": "true", "type": "statuses", "limit": "1"})
	data = answer.get("data") if answer and type(answer.get("data")) == "dict" else {}
	statuses = data.get("statuses") if listlike(data.get("statuses")) else []
	status = statuses[0] if statuses and type(statuses[0]) == "dict" else {}
	if str(status.get("uri", "") or "") != remote:
		return None
	return status_copy(acc, status, remote)

def status_copy(acc, status, remote):
	"""A status as a linked Mastodon account's server gives it, as a copy a
	claim names (reply_bears): who wrote it, by their id and address, the id
	on that server of what it answers, what it says as plain text, which a
	status, naming no comment, is told for the comment's by (reply_said),
	and its own page (copy_page)."""
	author = status.get("account") if type(status.get("account")) == "dict" else {}
	acct = str(author.get("acct", "") or "")
	server = str(acc.get("server", "") or "").split("://")[-1].split("/")[0]
	if acct and "@" not in acct and server:
		acct = acct + "@" + server
	return {"author": str(author.get("uri", "") or author.get("url", "") or ""), "address": "@" + acct if acct else "", "answers": [str(status.get("in_reply_to_id", "") or "")],
		"local": True, "account": acc["id"], "comment": None, "digest": None, "text": copy_text(status.get("content")), "url": copy_page(status.get("url"), remote)}

def bluesky_read(acc, remote):
	"""A post on Bluesky as the index gives it through an account
	(record_copy). None where the index does not give it, or gives it as
	another's."""
	answer = mochi.account.request(acc["id"], "GET", "app.bsky.feed.getPosts", query={"uris": remote})
	data = answer.get("data") if answer and type(answer.get("data")) == "dict" else {}
	posts = data.get("posts") if listlike(data.get("posts")) else []
	return record_copy(acc, posts[0] if posts and type(posts[0]) == "dict" else {}, remote)

def record_copy(acc, post, remote):
	"""A post on Bluesky as the index gives it, read (bluesky_read) or in a
	notification (account_interaction), as a copy a claim names
	(reply_bears): who wrote it, by their DID and handle, what it answers,
	the comment and the digest of the feed its record names (reply_record),
	both None where it names neither, as a post an app wrote or someone
	else's names none, and the digest empty where it names only the
	comment, its text, and its page on Bluesky by its DID and record key.
	None where it is not the post remote names, by the account remote
	names."""
	author = post.get("author") if type(post.get("author")) == "dict" else {}
	did = str(author.get("did", "") or "")
	parts = remote.split("/")
	if len(parts) != 5 or str(post.get("uri", "") or "") != remote or did != parts[2]:
		return None
	handle = str(author.get("handle", "") or "")
	record = post.get("record") if type(post.get("record")) == "dict" else {}
	reply = record.get("reply") if type(record.get("reply")) == "dict" else {}
	parent = reply.get("parent") if type(reply.get("parent")) == "dict" else {}
	marked = "mochi:comment" in record or "mochi:digest" in record
	return {"author": did, "address": "@" + handle if handle else "", "answers": [str(parent.get("uri", "") or "")],
		"local": False, "account": acc["id"], "comment": record.get("mochi:comment") if marked else None, "digest": (record.get("mochi:digest") or "") if marked else None,
		"text": str(record.get("text", "") or ""), "url": "https://bsky.app/profile/" + did + "/post/" + remote.split("/")[4]}

def followed_remote(acc, remote, note=None):
	"""The post here that a followed person's post became, where they are
	followed through the account; None otherwise. Where feeds of the user's
	follow them alike, the one whose comment a Note names (reply_note) is
	the post it answers."""
	if not remote:
		return None
	rows = mochi.db.rows("select p.* from posts p join source_posts s on s.post=p.id join sources o on o.id=s.source where p.remote=? and o.account=? limit 100", remote, acc["id"]) or []
	if not rows:
		return None
	named = reply_named(note) if type(note) == "dict" else None
	if named:
		for p in rows:
			if reply_digest(p["feed"], named[0]) == named[1]:
				return p
	return rows[0]

def fediverse_admitted(acc, post, actor):
	"""Whether a reply by a person on the fediverse may be a comment on the
	post: as the feed's rules have it for the feed's own posts, and on a post
	of a person followed through the account, also for that person and for
	anyone else the account follows, whose replies in the thread reach it
	because it follows them. The feed's rules always hold where they decide:
	a deny for the person or for anyone."""
	decided = network_comment(post["feed"], actor)
	if decided != None:
		return decided
	if fediverse_follower(acc, actor):
		return True
	if not post.get("remote") or not mochi.db.exists("select 1 from source_posts s join sources o on o.id=s.source where s.post=? and o.account=?", post["id"], acc["id"]):
		return False
	return actor == post.get("author") or followed_source(acc, actor) != None

def fediverse_may_comment(acc, feed_id, actor):
	"""Who may reply (decided 2026-10-02): the feed's own rules first
	(network_comment), and where they leave it to the person's standing, a
	follower of the account, as a subscriber may comment."""
	decided = network_comment(feed_id, actor)
	if decided != None:
		return decided
	return fediverse_follower(acc, actor)

def fediverse_follower(acc, actor):
	return len(mochi.account.followers(acc["id"], actor=actor) or []) > 0

# network_comment(feed_id, actor) -> True where the feed's rules let a person
# on another network comment, False where they refuse it, None where it is
# theirs as a subscriber's is: a follower's, and not a stranger's. The rules
# are walked as core walks them for a subscriber (check_access_user): the
# person's own rule first, then the one for anyone signed in ("+"), then the
# one for anyone ("*"), each by its rule for commenting, else for every
# operation, and the first that holds one decides. A grant to anyone signed in
# is how a public feed lets its subscribers comment, and is a follower's,
# whom the rule cannot name, while a grant to anyone is anyone's; a deny for
# anyone signed in, or for anyone where no rule for them decides, caps a
# follower as it caps a subscriber, however their reply arrives. Someone signed
# in nowhere the feed knows, as a web page's author is (signed=False), is
# walked as core walks an anonymous caller: their own rule, then the one for
# anyone, the rule for anyone signed in deciding nothing for them.
def network_comment(feed_id, actor, signed=True):
	rules = {}
	for rule in (mochi.access.list.resource("feed/" + feed_id) or []):
		rules[(rule.get("subject"), rule.get("operation"))] = bool(rule.get("grant"))
	if rules.get((actor, "manage")):
		return True
	decided = {}
	for subject in (actor, "+", "*"):
		decided[subject] = rules.get((subject, "comment"), rules.get((subject, "*")))
	if decided[actor] != None:
		return decided[actor]
	if not signed:
		return decided["*"]
	if decided["+"] == False:
		return False
	if decided["*"] == True:
		return True
	if decided["+"] == None and decided["*"] == False:
		return False
	return None

def fediverse_mentions(acc, note):
	for tag in note.get("tag") or []:
		if type(tag) == "dict" and str(tag.get("type", "")) == "Mention" and str(tag.get("href", "")) == acc.get("url", ""):
			return True
	return False

def comment_from_network(acc, post, parent, actor, name, page, body, format, remote, created):
	"""Store a comment by a person on another network, tell the owner and fan
	it out to the subscribers as any comment is."""
	feed_id = post["feed"]
	body = printable(body)
	comment_id = mochi.uid()
	mochi.db.execute("insert into comments ( id, feed, post, parent, subscriber, name, body, format, created, attachment, remote, page, account ) values ( ?, ?, ?, ?, ?, ?, ?, ?, ?, '', ?, ?, ? )",
		comment_id, feed_id, post["id"], parent, actor, name, body, format, created, remote, page, acc["id"])
	mochi.db.commit.fire("comments", "insert", comment_id)
	set_post_updated(post["id"], created)
	set_feed_updated(feed_id, created)
	me = service_identity()
	notify_comment(feed_id, me["id"] if me else "", {"id": comment_id, "post": post["id"], "parent": parent, "subscriber": actor, "name": name, "body": strip_html(body) if format == "html" else body})
	broadcast_event(feed_id, "comment/create", {"id": comment_id, "post": post["id"], "parent": parent, "created": created,
		"subscriber": actor, "name": name, "body": body, "format": format, "attachment": "", "remote": remote, "page": page}, "")
	return comment_id

def comment_edit_from_network(comment, body, edited):
	"""An edit of a comment from another network, applied and fanned out. Only
	the feed's owner can fan one out, so a comment held on another's feed is
	passed over: the owner's own event brings its edit."""
	if not owned(comment["feed"]):
		return
	body = printable(body)
	mochi.db.execute("update comments set body=?, edited=? where id=?", body, edited, comment["id"])
	mochi.db.commit.fire("comments", "update", comment["id"])
	set_post_updated(comment["post"])
	set_feed_updated(comment["feed"])
	broadcast_event(comment["feed"], "comment/edit", {"comment": comment["id"], "post": comment["post"], "body": body, "edited": edited}, "")

def comment_delete_from_network(comment):
	"""A deletion of a comment from another network, applied and fanned out;
	on another's feed passed over, as an edit is."""
	if not owned(comment["feed"]):
		return
	delete_comment_tree(comment["id"])
	set_post_updated(comment["post"])
	set_feed_updated(comment["feed"])
	broadcast_websocket(comment["feed"], {"type": "comment/delete", "feed": comment["feed"], "post": comment["post"], "comment": comment["id"], "sender": comment["subscriber"]})
	broadcast_event(comment["feed"], "comment/delete", {"comment": comment["id"], "post": comment["post"]}, "")

def reaction_from_network(kind, target, actor, name, reaction, remote=""):
	"""A reaction by a person on another network to a post or a comment, or its
	removal, applied and fanned out; a reaction raises a notification. Only
	the feed's owner can fan one out, so one on a comment of ours in another's
	feed is passed over. A removal there still takes away a row held here,
	fanning nothing out, so a Bluesky like that is gone is not asked after
	again (bluesky_likes_check). A removal that finds no row, as an undoing
	of a like never held, changes nothing and is told to no one."""
	feed_id = target["feed"]
	post_id, comment_id = (target["id"], "") if kind == "post" else (target["post"], target["id"])
	if not owned(feed_id):
		if reaction:
			return False
		if reaction_remove(feed_id, post_id, comment_id, actor):
			set_post_updated(post_id)
			if comment_id:
				set_feed_updated(feed_id)
		return False
	if not reaction and not reaction_remove(feed_id, post_id, comment_id, actor):
		return True
	if kind == "post":
		if reaction:
			mochi.db.execute("replace into reactions ( feed, post, subscriber, name, reaction, remote ) values ( ?, ?, ?, ?, ?, ? )", feed_id, post_id, actor, name, reaction, remote)
		update_post_scores(post_id)
		set_post_updated(post_id)
		broadcast_event(feed_id, "post/react", {"feed": feed_id, "post": post_id, "subscriber": actor, "name": name, "reaction": reaction}, "")
		broadcast_websocket(feed_id, {"type": "react/post", "feed": feed_id, "post": post_id, "sender": actor})
	else:
		if reaction:
			comment_reaction_set(target, actor, name, reaction)
		else:
			set_post_updated(post_id)
			set_feed_updated(feed_id)
		broadcast_event(feed_id, "comment/react", {"feed": feed_id, "post": post_id, "comment": comment_id, "subscriber": actor, "name": name, "reaction": reaction}, "")
		broadcast_websocket(feed_id, {"type": "react/comment", "feed": feed_id, "post": post_id, "comment": comment_id, "sender": actor})
	if reaction:
		me = service_identity()
		notify_reaction(feed_id, me["id"] if me else "", post_id, comment_id, actor, name, reaction)
	return True

def reaction_remove(feed_id, post_id, comment_id, actor):
	"""Take away a person's reaction to a post, or to a comment on it; answers
	whether there was one."""
	return mochi.db.execute("delete from reactions where feed=? and post=? and comment=? and subscriber=?", feed_id, post_id, comment_id, actor) > 0

def boost_from_network(acc, post, actor, delta):
	"""A boost of a post, or its undoing, counted on the post once a person:
	by the row kept of who boosted it, so a boost repeated counts once and
	an undoing by someone with no boost here takes nothing away."""
	if delta > 0:
		if not mochi.db.execute("insert or ignore into boosts ( post, actor, created ) values ( ?, ?, ? )", post["id"], actor, mochi.time.now()):
			return
		mochi.db.execute("update posts set boosts=boosts+1 where id=?", post["id"])
	else:
		if not mochi.db.execute("delete from boosts where post=? and actor=?", post["id"], actor):
			return
		mochi.db.execute("update posts set boosts=max(boosts-1, 0) where id=?", post["id"])
	set_post_updated(post["id"])
	if delta > 0:
		person = account_person(actor)
		account_notify(acc, "notifications.account.shared", person["name"], text_cut(strip_html(post["body"]), 200), post_url(post["feed"], post["id"]), "boost:" + actor + ":" + post["id"])

def follow_event(actor, activity):
	"""The key of the notification of a follow: the Follow activity's own id,
	so the same activity delivered again tells no one twice while a follow
	made again, after an unfollow, is a new activity and is told. Digested,
	as an id is an address of any length; one with none is keyed on the
	follower and when it arrived."""
	id = activity.get("id")
	if type(id) == "string" and id:
		return "follow:" + mochi.crypto.hash.sha256(id)
	return "follow:" + actor + ":" + str(mochi.time.now())

def function_activitypub_receive(context, account, activities):
	"""The activities core's engine queued for a hosted account, each verified
	as from the actor it names. A follow and a mention raise notifications;
	a reply, a like, a boost and their undoing, an edit and a delete act on
	the posts the account published and the comments under them."""
	acc = mochi.account.get(account)
	if not acc or not hosted_fediverse(acc):
		return None
	for item in activities or []:
		if type(item) != "dict":
			continue
		actor = str(item.get("actor", "") or "")
		kind = str(item.get("type", "") or "")
		activity = item.get("activity")
		if type(activity) != "dict" or not actor:
			continue
		object = activity.get("object")
		# A direct message is chat's, kept as a conversation (phase 22); a
		# vote in a poll comes direct too, and stays here.
		if kind == "Create" and type(object) == "dict" and object_direct(object) and not poll_vote_shaped(object):
			continue
		# What a followed person sends comes first (phase 17): their posts and
		# boosts, their edits and deletions of them, their move.
		if kind in ("Create", "Announce", "Update", "Delete", "Move") and followed_received(acc, actor, kind, activity):
			continue
		if kind == "Follow":
			person = account_person(actor)
			account_notify(acc, "notifications.account.followed", person["name"], person["address"], person["page"], follow_event(actor, activity))
		elif kind == "Create":
			fediverse_created(acc, actor, object)
		elif kind == "Update":
			fediverse_updated(acc, actor, object)
		elif kind == "Delete":
			fediverse_deleted(acc, actor, object)
		elif kind == "Like":
			fediverse_reacted(acc, actor, object, "like")
		elif kind == "EmojiReact":
			fediverse_reacted(acc, actor, object, FEDIVERSE_REACTIONS.get(str(activity.get("content", "") or "").strip(), ""))
		elif kind == "Announce":
			fediverse_announced(acc, actor, object, 1)
		elif kind == "Undo" and type(object) == "dict":
			inner = str(object.get("type", "") or "")
			if inner in ("Like", "EmojiReact"):
				fediverse_reacted(acc, actor, object.get("object"), "")
			elif inner == "Announce":
				fediverse_announced(acc, actor, object.get("object"), -1)
	return None

def reply_digest(feed_id, comment_id):
	"""The feed a reply's Note names (reply_note), as a digest of the feed's
	id with the comment's: a server that holds the feed can tell it from the
	comment the Note names. A private feed's id is known only to those who
	hold it, so no one else learns the feed, its members or what it follows,
	nor links two of its replies; a public feed's id is in the directory, and
	anyone trying those ids can find it."""
	return mochi.crypto.hash.sha256("feed:" + feed_id + ":" + comment_id)

def fediverse_copy(note, ours, target):
	"""Whether a Note naming a comment (reply_note) is that comment's copy
	here, which the comment's own event brings, carrying the Note among its
	replies, whichever arrives first: where what it answers is held (target),
	when that is in the feed it names, since a post or comment of another
	feed gets no such event; where it answers nothing held, when it names a
	feed held here. A Note naming no feed, as one sent before replies named
	it, is a copy where it answers a place of ours (ours), though it
	confirms no claim (reply_confirm). The Note is never taken as the
	comment by what it claims alone, since any server could name any
	comment: its arrival is kept, for the comment's event to confirm by
	claiming it."""
	comment = note.get("mochi:comment")
	if type(comment) != "string" or not comment or len(comment) > 100:
		return False
	if note.get("mochi:digest") == None:
		return bool(ours)
	named = reply_named(note)
	if not named:
		return False
	digest = named[1]
	if target:
		return reply_digest(target["feed"], comment) == digest
	for f in mochi.db.rows("select id from feeds") or []:
		if reply_digest(f["id"], comment) == digest:
			return True
	return False

def fediverse_created(acc, actor, note):
	"""A Note from the fediverse: a reply to a post the account published or to
	a comment under one becomes a comment by its author; one that only
	mentions the account, answers a comment of ours on another's feed, or
	comes from someone who may not comment, raises a notification."""
	if type(note) != "dict" or str(note.get("type", "") or "") not in ("Note", "Article", "Page", "Question"):
		return
	remote = object_id_of(note)
	if not remote or len(remote) > 2000 or not same_host(remote, actor) or object_id_of(note.get("attributedTo")) not in ("", actor):
		return
	# A reply of our own arriving by the network after its event, or one seen
	# already, is not stored again (decision 31): one the account made, or a
	# comment or a reply held on a feed of the user's own, as fediverse_target
	# finds them. A comment's event claims each reply by its id on the
	# fediverse, the one its Note carries; a claim counts where the Note names
	# the comment, kept here as it arrives (reply_confirm, reply_claimed), and
	# a status made through a linked Mastodon
	# account, which names none, is known on the server that made it, which
	# keeps it by that id as its own (reply_publish). One a claim names that
	# no copy has confirmed yet, as a status naming no comment, delivered
	# within seconds while its check waits, is tested as it came, and is the
	# comment's copy where it bears the claim out (reply_arrived).
	reply_confirm(note, actor)
	held, _ = fediverse_target(acc["id"], remote)
	if held:
		return
	if reply_arrived(remote, lambda: note_copy(acc, note, actor)):
		return
	answered = object_id_of(note.get("inReplyTo"))
	kind, target = fediverse_target(acc["id"], answered)
	ours = kind
	if not kind:
		# A reply to a followed person's post, in their thread there.
		target = followed_remote(acc, answered, note)
		kind = "post" if target else None
	if fediverse_copy(note, ours, target):
		return
	post = None
	if kind:
		post = target if kind == "post" else mochi.db.row("select * from posts where id=?", target["post"])
		if not post:
			return
		# What answers a comment of ours on another's feed is not taken as a
		# comment: only the feed's owner can take one to its subscribers
		# (reaction_from_network). It is told to the account instead, as a
		# linked account's is (account_notification), unless the feed's own
		# event has brought it here already, told as the feed's comment
		# (notify_comment): the owner speaks for its own feed, and for no
		# other.
		if not owned(post["feed"]):
			if mochi.db.exists("select 1 from comments where feed=? and remote=? and subscriber=?", post["feed"], remote, actor):
				return
			kind = None
	if not kind:
		fediverse_told(acc, actor, note, remote, answered)
		return
	# A vote in a poll the account published: a Note with the option's name
	# and no content, in reply to the Question (phase 17).
	if kind == "post" and note.get("name") and not str(note.get("content", "") or "").strip() and poll_of(post):
		vote_from_network(acc, post, actor, str(note.get("name")))
		return
	# A reply from someone who may not comment is no comment, and is told to
	# the account as it would be on another's feed.
	if not fediverse_admitted(acc, post, actor):
		mochi.log.info("Feeds taking a reply from %s as no comment: not allowed to comment on feed %s", actor, post["feed"])
		fediverse_told(acc, actor, note, remote, answered)
		return
	body = mochi.text.clean(str(note.get("content", "") or ""))
	if not body.strip() or not mochi.text.valid(body, "text"):
		return
	person = account_person(actor)
	comment_from_network(acc, post, target["id"] if kind == "comment" else "", actor, person["name"], person["page"], body, "html", remote, fediverse_time(note.get("published")))

def fediverse_told(acc, actor, note, remote, answered):
	"""A Note not taken as a comment, told to the account: an answer to what a
	comment of ours went out as through the account as a reply, mentioning
	the account or not, and any other that mentions the account as a
	mention."""
	replied = bool(answered) and mochi.db.exists("select 1 from replies where account=? and remote=?", acc["id"], answered)
	if not replied and not fediverse_mentions(acc, note):
		return
	person = account_person(actor)
	content = text_cut(strip_html(str(note.get("content", "") or "")), 200) or person["address"]
	account_notify(acc, "notifications.account.replied" if replied else "notifications.account.mention", person["name"], content, safe_link(str(note.get("url", "") or "")) or remote, "mention:" + remote)

def fediverse_updated(acc, actor, note):
	"""A person's edit of their own comment, wherever it is held: on the
	user's feeds it is applied, and on another's passed over
	(comment_edit_from_network)."""
	if type(note) != "dict":
		return
	remote = object_id_of(note)
	comments = mochi.db.rows("select * from comments where remote=? and subscriber=?", remote, actor) if remote else []
	if not comments:
		return
	body = mochi.text.clean(str(note.get("content", "") or ""))
	if not body.strip() or not mochi.text.valid(body, "text"):
		return
	edited = fediverse_time(note.get("updated"))
	for comment in comments:
		comment_edit_from_network(comment, body, edited)

def fediverse_deleted(acc, actor, object):
	"""A person's deletion of their own comment, wherever it is held, as an
	edit is. A deleted account leaves its comments, as a Mochi member's
	deletion does."""
	remote = object_id_of(object)
	if not remote or remote == actor:
		return
	for comment in mochi.db.rows("select * from comments where remote=? and subscriber=?", remote, actor):
		comment_delete_from_network(comment)

def fediverse_reacted(acc, actor, object, reaction):
	"""A Like or an emoji reaction, or its undoing, on a post or a comment.
	One on what a comment of ours on another's feed went out as through the
	account, which only the feed's owner can take to its subscribers, is told
	to the account instead, as a linked account's is (account_notification)."""
	remote = object_id_of(object)
	kind, target = fediverse_target(acc["id"], remote)
	if not kind:
		return
	if reaction and not is_reaction_valid(reaction)["valid"]:
		return
	person = account_person(actor)
	if reaction_from_network(kind, target, actor, person["name"], reaction) or not reaction or kind != "comment":
		return
	if not mochi.db.exists("select 1 from replies where comment=? and account=? and remote=?", target["id"], acc["id"], remote):
		return
	body = text_cut(strip_html(target["body"]) if target.get("format") == "html" else target["body"], 200) or person["address"]
	url = post_url(target["feed"], target["post"])
	event = "reaction:" + actor + ":" + target["id"] + ":" + reaction
	if reaction == "like":
		account_notify(acc, "notifications.account.liked", person["name"], body, url, event)
	else:
		account_notify(acc, "notifications.body.reacted_to_your_comment", person["name"], body, url, event, reaction=REACTION_EMOJI.get(reaction, reaction))

def fediverse_announced(acc, actor, object, delta):
	"""A boost of a post the account published, or its undoing. A boost of
	what a comment of ours went out as through the account, of which feeds
	keeps no count, is told to the account, as a linked account's is
	(account_notification)."""
	remote = object_id_of(object)
	kind, target = fediverse_target(acc["id"], remote)
	if kind == "post":
		boost_from_network(acc, target, actor, delta)
		return
	if kind != "comment" or delta <= 0:
		return
	if not mochi.db.exists("select 1 from replies where comment=? and account=? and remote=?", target["id"], acc["id"], remote):
		return
	person = account_person(actor)
	body = text_cut(strip_html(target["body"]) if target.get("format") == "html" else target["body"], 200) or person["address"]
	account_notify(acc, "notifications.account.shared", person["name"], body, post_url(target["feed"], target["post"]), "boost:" + actor + ":" + target["id"])

# === Through a linked account ===

def account_interaction(acc, raw):
	"""A reply, a like or a share of a copy published through a linked account,
	read from the account's notifications, back to the post (decision 9).
	True when it landed on a feed's post, whose own notification tells of it."""
	if acc["type"] == "mastodon":
		kind = str(raw.get("type", "") or "")
		status = raw.get("status") if type(raw.get("status")) == "dict" else None
		person = raw.get("account") if type(raw.get("account")) == "dict" else {}
		if not status or not person:
			return
		actor = str(person.get("uri") or person.get("url") or "")
		name = str(person.get("display_name") or person.get("acct") or "")[:100]
		page = safe_link(str(person.get("url", "") or ""))
		if not mochi.text.valid(actor, "author") or mochi.text.valid(actor, "entity"):
			return
		if kind == "mention":
			post, parent = linked_answered(acc, str(status.get("in_reply_to_id", "") or ""))
			remote = str(status.get("uri", "") or status.get("url", "") or "")
			if post and remote:
				return linked_comment(acc, post, parent, actor, name, page, mochi.text.clean(str(status.get("content", "") or "")), "html", remote, status.get("created_at"), lambda: status_copy(acc, status, remote))
		elif kind == "favourite":
			# Of a post's copy, or of a comment's reply.
			target_kind, target = fediverse_target(acc["id"], str(status.get("id", "") or ""))
			if target_kind:
				return reaction_from_network(target_kind, target, actor, name, "like")
		elif kind == "reblog":
			copy = linked_copy(acc, str(status.get("id", "") or ""))
			if copy:
				boost_from_network(acc, copy, actor, 1)
				return True
	elif acc["type"] == "bluesky":
		reason = str(raw.get("reason", "") or "")
		author = raw.get("author") if type(raw.get("author")) == "dict" else {}
		record = raw.get("record") if type(raw.get("record")) == "dict" else {}
		actor = str(author.get("did", "") or "")
		handle = str(author.get("handle", "") or "")
		name = str(author.get("displayName") or handle or "")[:100]
		page = "https://bsky.app/profile/" + handle if handle else ""
		if not actor or not mochi.text.valid(actor, "author"):
			return
		if reason == "reply":
			answered = record.get("reply", {}).get("parent", {}) if type(record.get("reply")) == "dict" else {}
			post, parent = linked_answered(acc, str(answered.get("uri", "") or "") if type(answered) == "dict" else "")
			remote = str(raw.get("uri", "") or "")
			if post and remote:
				return linked_comment(acc, post, parent, actor, name, page, str(record.get("text", "") or ""), "text", remote, record.get("createdAt"), lambda: record_copy(acc, raw, remote))
		elif reason == "like":
			# Of a post's copy, or of a comment's reply.
			target_kind, target = fediverse_target(acc["id"], str(raw.get("reasonSubject", "") or ""))
			if target_kind:
				return reaction_from_network(target_kind, target, actor, name, "like")
		elif reason == "repost":
			copy = linked_copy(acc, str(raw.get("reasonSubject", "") or ""))
			if copy:
				boost_from_network(acc, copy, actor, 1)
				return True

def bluesky_likes_check(acc):
	"""Take back the reactions from Bluesky whose likes are gone: Bluesky's
	notifications report a like but never its undoing, so each of the
	account's posts and replies of the last 30 days that holds likes from
	Bluesky is asked of the index who still likes it - every copy of it on
	Bluesky, since a reaction does not say which copy was liked."""
	standin = development_standin()
	if standin.get("likes") == False and development_standing(standin, acc):
		return
	since = mochi.time.now() - BLUESKY_LIKES_WINDOW
	held = []
	for row in mochi.db.rows("select distinct post from copies where account=? and network='bluesky' and created>?", acc["id"], since):
		held.append(("post", row["post"]))
	for row in mochi.db.rows("select distinct comment from replies where account=? and network='bluesky' and created>?", acc["id"], since):
		held.append(("comment", row["comment"]))
	for kind, id in held:
		if kind == "post":
			rows = mochi.db.rows("select subscriber, name from reactions where post=? and comment='' and reaction='like' and subscriber like 'did:%'", id)
			remotes = [row["remote"] for row in mochi.db.rows("select remote from copies where post=? and network='bluesky'", id)]
		else:
			rows = mochi.db.rows("select subscriber, name from reactions where comment=? and reaction='like' and subscriber like 'did:%'", id)
			remotes = [row["remote"] for row in mochi.db.rows("select remote from replies where comment=? and network='bluesky'", id)]
		if not rows:
			continue
		likers = {}
		for remote in remotes:
			found = bluesky_likers(acc, remote)
			if found == None:
				likers = None
				break
			likers.update(found)
		if likers == None:
			continue
		target = mochi.db.row("select * from posts where id=?", id) if kind == "post" else mochi.db.row("select * from comments where id=?", id)
		if not target:
			continue
		for row in rows:
			if row["subscriber"] not in likers:
				reaction_from_network(kind, target, row["subscriber"], row["name"], "")

def bluesky_likers(acc, uri):
	"""Who likes a record, as the index answers through the account: a dict
	of their identifiers, or None where the index did not answer in full, so
	that nothing is taken back on a failure."""
	standin = development_standin()
	answers = standin.get("likers")
	if type(answers) == "dict" and (not standin.get("accounts") or development_standing(standin, acc)):
		for piece, likers in answers.items():
			if piece and piece in uri:
				return likers
		return answers.get("") or {}
	likers = {}
	cursor = ""
	for _ in range(BLUESKY_LIKERS_PAGES):
		query = {"uri": uri, "limit": "100"}
		if cursor:
			query["cursor"] = cursor
		answer = mochi.account.request(acc["id"], "GET", "app.bsky.feed.getLikes", query=query)
		if not answer or answer.get("status") != 200 or type(answer.get("data")) != "dict":
			return None
		data = answer["data"]
		likes = data.get("likes")
		if not listlike(likes):
			return None
		for like in likes:
			actor = like.get("actor") if type(like) == "dict" else None
			if type(actor) == "dict" and actor.get("did"):
				likers[str(actor["did"])] = True
		cursor = str(data.get("cursor", "") or "")
		if not cursor or not likes:
			return likers
	return None

def linked_copy(acc, remote):
	"""The post whose copy through the account has this id there, or None."""
	if not remote:
		return None
	row = mochi.db.row("select post from copies where account=? and remote=?", acc["id"], remote)
	if not row:
		return None
	return mochi.db.row("select * from posts where id=?", row["post"])

def linked_answered(acc, remote):
	"""What a reply read from an account's notifications answers: the post
	whose copy through the account has this id there, or the comment whose
	reply through it does (decision 31). Answers (post, the comment's id or
	""), or (None, "")."""
	post = linked_copy(acc, remote)
	if post:
		return post, ""
	if not remote:
		return None, ""
	reply = mochi.db.row("select comment from replies where account=? and remote=?", acc["id"], remote)
	comment = mochi.db.row("select id, post from comments where id=?", reply["comment"]) if reply else None
	if not comment:
		return None, ""
	return mochi.db.row("select * from posts where id=?", comment["post"]), comment["id"]

def linked_comment(acc, post, parent, actor, name, page, body, format, remote, created, made):
	"""A reply read from a linked account's notifications as a comment on the
	post, under the comment it answers where it answers one, once; the feed's
	deny rules apply, since the account's own network admitted the reply.
	One a claim names that no copy has confirmed yet is tested as it came,
	made by made, and is the comment's copy where it bears the claim out
	(reply_arrived). True when the reply is on the post, now or from
	before."""
	held, _ = fediverse_target(acc["id"], remote)
	if held:
		return True
	if reply_arrived(remote, made):
		return True
	# One on a comment of ours in another's feed is told as any reply is: only
	# the feed's owner can take a comment to its subscribers. Where the feed's
	# own event has brought it already, it was told there.
	if not owned(post["feed"]):
		return mochi.db.exists("select 1 from comments where feed=? and remote=? and subscriber=?", post["feed"], remote, actor)
	if network_comment(post["feed"], actor) == False:
		return False
	if not body.strip() or not mochi.text.valid(body, "text"):
		return False
	comment_from_network(acc, post, parent, actor, name, page, body, format, remote, fediverse_time(created))
	return True

# === The reply control and the owner's moderation ===

def action_reply(a):
	"""The reply control of a public feed page: a visitor gives the handle of
	their account elsewhere and is answered the page on their own server that
	replies to the post's copy on the fediverse, or to the original of a post
	from there that the feed boosted, as the follow control does. Public,
	since the visitor has no account here."""
	feed = get_feed(a)
	if not feed:
		a.error.label(404, "errors.feed_not_found")
		return
	if feed.get("privacy", "public") != "public":
		a.error.label(403, "errors.access_denied")
		return
	post_id = a.input("post", "")
	post = mochi.db.row("select author, remote, data from posts where id=? and feed=?", post_id, feed["id"]) if mochi.text.valid(post_id, "id") else None
	copy = None
	if post and mochi.db.exists("select 1 from copies where post=? and network='fediverse' and account!=''", post_id):
		copy = post_original(post) or mochi.db.row("select remote from copies where post=? and network='fediverse' and account!='' order by created limit 1", post_id)
	if not copy:
		a.error.label(404, "errors.reply_not_found")
		return
	handle = a.input("handle", "").strip()
	if handle.startswith("@"):
		handle = handle[1:]
	if not handle or len(handle) > 255 or "@" not in handle or " " in handle:
		a.error.label(400, "errors.invalid_handle")
		return
	found = mochi.account.resolve(handle)
	if not found:
		a.error.label(404, "errors.server_not_found")
		return
	if not found.get("subscribe"):
		# A server with no such page: the visitor searches for the post's
		# copy in their own app instead.
		a.error.label(404, "errors.no_subscribe", address=copy["remote"])
		return
	a.json({"url": found["subscribe"].replace("{uri}", copy["remote"])})

def comment_outsider(a):
	"""The comment the route names, on a feed the caller manages, by a person
	on another network; None with the error written otherwise."""
	if not a.user or not a.user.identity or not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return None
	feed = get_feed(a)
	if not feed or not check_access(a, feed["id"], "manage"):
		a.error.label(403, "errors.access_denied")
		return None
	row = mochi.db.row("select * from comments where id=? and feed=?", a.input("comment"), feed["id"])
	if not row:
		a.error.label(404, "errors.comment_not_found")
		return None
	if mochi.text.valid(row["subscriber"], "entity") or not row.get("account"):
		a.error.label(400, "errors.not_outside_author")
		return None
	return row

def action_comment_block(a):
	"""Block the person behind a comment from another network: nothing more of
	theirs reaches the owner's accounts, and they are no longer a follower."""
	row = comment_outsider(a)
	if not row:
		return
	mochi.account.block.add(row["subscriber"])
	return {"data": {"blocked": row["subscriber"]}}

def action_comment_mute(a):
	"""Mute the person behind a comment from another network: they may still
	follow, but nothing more of theirs reaches the apps."""
	row = comment_outsider(a)
	if not row:
		return
	mochi.account.mute.add(row["subscriber"])
	return {"data": {"muted": row["subscriber"]}}

def action_comment_report(a):
	"""Report the person behind a comment from another network to their own
	server's moderators, with the comment and the reason given."""
	row = comment_outsider(a)
	if not row:
		return
	reason = a.input("reason", "") or ""
	if len(reason) > 2000:
		a.error.label(400, "errors.invalid_body")
		return
	objects = [row["remote"]] if row.get("remote") else []
	mochi.account.report(row["account"], row["subscriber"], objects=objects, content=reason)
	return {"data": {"reported": row["subscriber"]}}

# === Following with no account (the federation plan, phase 13) ===
#
# A public account or community on another network is followed as a source of
# a feed by its handle or link, with no account of the owner's on that network:
# a Mastodon or Lemmy account or community through the web feed its server
# publishes, as an rss source; a Bluesky account through its post records,
# which its data server serves to anyone, as the source type person/posts. The
# same lookup serves the search page, where a handle or a post link is looked
# up, and a post's first link to a post on another network is quoted with the
# post.

PERSON_TYPES = ["person/posts"]

# The stand-in for an account where a public person is read with none: the
# network for the item's shape, no id for the copies' guards.
PERSON_ACCOUNT = {"id": "", "type": "bluesky"}

# What a quote keeps of a post's text.
QUOTE_TEXT = 2000

# Seconds a step of a follows import spends before booking the next.
FOLLOWS_BUDGET = 40

# === Lookup ===

def lookup_person(query):
	"""Look a handle or link up: a person or community on another network as
	mochi.account.resolve answers it, with the kind "person" or "group", or a
	post as mochi.url.quote answers it, with the kind "post". None when the
	query names neither."""
	q = query.strip()
	if not q or len(q) > 2048 or " " in q:
		return None
	if q.startswith("http://") or q.startswith("https://"):
		# On the Bluesky app a post link names the account and the record; a
		# profile link names the account by handle or identifier.
		parts = q.split("bsky.app/profile/", 1)
		if len(parts) == 2 and parts[0] in ("https://", "http://"):
			if "/post/" in parts[1]:
				return lookup_post(q)
			q = parts[1].strip("/").split("?", 1)[0]
		else:
			found = mochi.account.resolve(q)
			if found:
				return lookup_present(found)
			return lookup_post(q)
	elif q.startswith("!") or q.startswith("@"):
		q = q[1:]
	found = mochi.account.resolve(q)
	return lookup_present(found) if found else None

def lookup_present(found):
	"""A resolved person or community as the client shows it."""
	return {
		"kind": "group" if found.get("type") == "group" else "person",
		"network": found.get("network", ""),
		"id": found.get("id", ""),
		"name": found.get("name") or found.get("address") or "",
		"address": found.get("address", ""),
		"avatar": safe_link(found.get("avatar", "")),
		"url": safe_link(found.get("url", "")),
		"username": found.get("username", ""),
		"host": found.get("host", ""),
	}

def lookup_post(link):
	"""A post at a link, as a quote, with its author."""
	quote = sanitize_quote(mochi.url.quote(link))
	if not quote:
		return None
	return {"kind": "post", "network": quote.get("network", ""), "quote": quote}

def action_lookup(a):
	"""A handle or link looked up from search."""
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	query = a.input("query", "")
	if not query.strip():
		a.error.label(400, "errors.no_search_entered")
		return
	found = lookup_person(query)
	if not found:
		a.error.label(404, "errors.person_not_found")
		return
	a.json(found)

# === Sources ===

def person_feeds(found):
	"""Where a fediverse server may publish a person's or community's posts as
	a web feed, in the forms Mastodon, Lemmy, Pleroma, Misskey and Pixelfed
	use, likeliest first: beside the page their actor document names, and on
	the server it is served from, its scheme and port as it gives them."""
	host, name, page = found.get("host", ""), found.get("username", ""), found.get("url", "")
	if not host or not name:
		return []
	base = person_origin(found)
	if found.get("kind") == "group":
		return [base + "/feeds/c/" + name + ".xml?sort=New"]
	urls = []
	if person_link(page):
		urls.append(page + ".rss")
	urls.append(base + "/feeds/u/" + name + ".xml?sort=New")
	urls.append(base + "/users/" + name + "/feed.atom")
	urls.append(base + "/@" + name + ".atom")
	urls.append(base + "/users/" + name + ".atom")
	return urls

def person_link(link):
	"""Whether an address a person's actor document names is a web address:
	those are the ones their feeds can sit beside."""
	return (link.startswith("https://") or link.startswith("http://")) and bool(link_server(link))

def person_origin(found):
	"""The scheme, host and port a person's documents are served from: those
	of the actor id their lookup answered, which core fetched under its own
	rules, else of their page, else https at their host."""
	for link in (found.get("id", ""), found.get("url", "")):
		if person_link(link):
			scheme, rest = link.split("://", 1)
			return scheme + "://" + rest.split("/", 1)[0].split("?", 1)[0].split("#", 1)[0].split("@")[-1]
	return "https://" + found.get("host", "")

def person_feed(found, urls=None):
	"""The first web feed of a person's or community's that answers, of urls
	or else of every form their server may use, with its document, or (None,
	None)."""
	for url in (person_feeds(found) if urls == None else urls):
		result = mochi.rss.fetch(url, {})
		status = result.get("status", 0)
		if status >= 200 and status < 300 and (result.get("items") or result.get("title")):
			return (url, result)
	return (None, None)

def sources_add_person(a, feed, query, name):
	"""Follow a public account or community by handle or link: through its
	server's web feed on the fediverse, through its post records on Bluesky."""
	found = lookup_person(query)
	if not found:
		a.error.label(404, "errors.person_not_found")
		return
	if found["kind"] == "post":
		a.error.label(400, "errors.not_a_person")
		return
	name = name or found["name"]
	if found["network"] == "bluesky":
		if mochi.db.exists("select 1 from sources where feed=? and type='person/posts' and url=?", feed["id"], found["id"]):
			a.error.label(400, "errors.source_exists")
			return
		# A user with a hosted Bluesky account follows with it, so the follow
		# shows on Bluesky; their posts are still read by polling, since the
		# network pushes nothing to a follower (phase 19). Without one, the
		# person's public records are read as before.
		acc = follow_account(a.input("account", ""), "bluesky") if found.get("id") else None
		if acc:
			source, count = person_follow_create(feed, found, acc, name, a.user.identity.id)
			if not source:
				a.error.label(502, "errors.follow_not_sent")
				return
			return {"data": {"source": source, "ingested": count, "state": source_state(source)}}
		source, count = person_source_create(feed["id"], found["id"], name, a.user.identity.id)
		return {"data": {"source": source, "ingested": count}}
	# On the fediverse a user with a hosted account follows with it, and
	# their posts arrive as they are made (phase 17); without one, through
	# the person's web feed.
	acc = follow_account(a.input("account", "")) if found["network"] == "fediverse" and found.get("id") else None
	if acc:
		if mochi.db.exists("select 1 from sources where feed=? and type='person/posts' and url=?", feed["id"], found["id"]):
			a.error.label(400, "errors.source_exists")
			return
		source, count = person_follow_create(feed, found, acc, name, a.user.identity.id)
		if not source:
			a.error.label(502, "errors.follow_not_sent")
			return
		return {"data": {"source": source, "ingested": count, "state": source_state(source)}}
	url, result = person_feed(found)
	if not url:
		a.error.label(502, "errors.no_feed_for_person")
		return
	return sources_add_rss(a, feed, url, name, result)

def bluesky_feed_uri(query):
	"""The record URI of a Bluesky custom feed or list, from its link on the
	Bluesky app (profile/<actor>/feed/<key>, profile/<actor>/lists/<key>) or
	the URI itself; the actor a handle is resolved to its identifier. Answers
	(type, uri) or (None, None)."""
	q = query.strip()
	actor, kind, rkey = "", "", ""
	if q.startswith("at://"):
		parts = q[5:].split("/")
		if len(parts) == 3:
			actor, rkey = parts[0], parts[2]
			kind = {"app.bsky.feed.generator": "generator/posts", "app.bsky.graph.list": "list/posts"}.get(parts[1], "")
	else:
		parts = q.split("bsky.app/profile/", 1)
		if len(parts) == 2 and parts[0] in ("https://", "http://"):
			path = parts[1].split("?", 1)[0].strip("/").split("/")
			if len(path) == 3:
				actor, rkey = path[0], path[2]
				kind = {"feed": "generator/posts", "lists": "list/posts"}.get(path[1], "")
	if not actor or not kind or not rkey or not mochi.text.valid(rkey, "text") or len(rkey) > 512:
		return None, None
	if not actor.startswith("did:"):
		found = mochi.account.resolve(actor)
		if not found or found.get("network") != "bluesky" or not found.get("id"):
			return None, None
		actor = found["id"]
	collection = "app.bsky.feed.generator" if kind == "generator/posts" else "app.bsky.graph.list"
	return kind, "at://" + actor + "/" + collection + "/" + rkey

def sources_add_bluesky(a, feed, query, name):
	"""A Bluesky custom feed or list as a source, read through one of the
	user's accounts on Bluesky (the index answers a signed-in account), polled
	on the sources schedule (phase 19)."""
	acc = bluesky_account(a.input("account", ""))
	if not acc:
		a.error.label(404, "errors.account_not_found")
		return
	kind, uri = bluesky_feed_uri(query)
	if not kind:
		a.error.label(400, "errors.not_a_bluesky_feed")
		return
	if mochi.db.exists("select 1 from sources where feed=? and type=? and url=?", feed["id"], kind, uri):
		a.error.label(400, "errors.source_exists")
		return
	source_id = mochi.uid()
	now = mochi.time.now()
	base = 300
	mochi.db.execute("insert into sources (id, feed, type, url, name, account, credibility, base, max, interval, next, jitter, changed, fetched) values (?, ?, ?, ?, ?, ?, 100, ?, 86400, ?, ?, 60, ?, ?)",
		source_id, feed["id"], kind, uri, name or uri.rsplit("/", 1)[-1], acc["id"], base, base, now + base + 60, now, now)
	source = mochi.db.row("select * from sources where id=?", source_id)
	count, _ = poll_bluesky_feed_source(source, a.user.identity.id, None)
	mochi.schedule.after("schedule_sources_poll", {"feed": feed["id"]}, base)
	ensure_sources_watchdog()
	return {"data": {"source": mochi.db.row("select * from sources where id=?", source_id), "ingested": count}}

def poll_bluesky_feed_source(source, user_id=None, deadline=None):
	"""Read the newest page of a Bluesky custom feed or list through the
	source's account and make posts of what is new. Answers (count, complete)."""
	now = mochi.time.now()
	acc = publish_account(source.get("account", "")) or bluesky_account("")
	new_count, complete = 0, True
	if acc:
		if source["type"] == "generator/posts":
			answer = mochi.account.request(acc["id"], "GET", "app.bsky.feed.getFeed", query={"feed": source["url"], "limit": str(ACCOUNT_PAGE)})
		else:
			answer = mochi.account.request(acc["id"], "GET", "app.bsky.feed.getListFeed", query={"list": source["url"], "limit": str(ACCOUNT_PAGE)})
		data = answer.get("data") if answer and type(answer.get("data")) == "dict" else {}
		items = data.get("feed") if listlike(data.get("feed")) else []
		feed = mochi.db.row("select * from feeds where id=?", source["feed"])
		new_count, complete = ingest_account_items(feed, source, PERSON_ACCOUNT, items, user_id, deadline)
	source_polled(source, new_count, now)
	return (new_count, complete)

def person_source_create(feed_id, did, name, user_id):
	"""The person/posts source row for a Bluesky account, with its newest
	page as the source's history, as an RSS source's document is. Answers
	(source, ingested)."""
	source_id = mochi.uid()
	now = mochi.time.now()
	base = 300
	mochi.db.execute("insert into sources (id, feed, type, url, name, credibility, base, max, interval, next, jitter, changed, fetched) values (?, ?, 'person/posts', ?, ?, 100, ?, 86400, ?, ?, 60, ?, ?)",
		source_id, feed_id, did, name, base, base, now + base + 60, now, now)
	source = mochi.db.row("select * from sources where id=?", source_id)
	count, _ = poll_person_source(source, user_id, None)
	mochi.schedule.after("schedule_sources_poll", {"feed": feed_id}, base)
	ensure_sources_watchdog()
	return (mochi.db.row("select * from sources where id=?", source_id), count)

def poll_person_source(source, user_id=None, deadline=None):
	"""Read the newest page of a followed Bluesky account's posts from its
	data server and make posts of what is new. A server that does not answer
	is a poll with nothing new. Answers (count, complete)."""
	now = mochi.time.now()
	page = mochi.account.posts(source["url"], limit=ACCOUNT_PAGE)
	feed = mochi.db.row("select * from feeds where id=?", source["feed"])
	new_count, complete = ingest_account_items(feed, source, PERSON_ACCOUNT, (page or {}).get("items") or [], user_id, deadline)
	source_polled(source, new_count, now)
	return (new_count, complete)

# === Quotes ===

def quote_link(body):
	"""The first web link in a post's text, which may be a post on another
	network."""
	for token in body.split():
		for prefix in ("https://", "http://"):
			at = token.find(prefix)
			if at >= 0:
				link = token[at:].rstrip(".,;:!?)]}>'\"")
				if "." in link[len(prefix):]:
					return link
	return None

def post_quote(body):
	"""The post on another network a post's first link names, or None."""
	link = quote_link(body)
	if not link:
		return None
	return sanitize_quote(mochi.url.quote(link))

def sanitize_quote(quote):
	"""A quote as it is kept and sent: known fields only, links safe, the text
	cut; None where it is not a quote of a post."""
	if type(quote) != "dict":
		return None
	url = safe_link(str(quote.get("url", "") or ""))
	text = str(quote.get("text", "") or "")
	image = safe_link(str(quote.get("image", "") or ""))
	if not url or not text and not image:
		return None
	clean = {
		"network": str(quote.get("network", "") or ""),
		"url": url,
		"id": str(quote.get("id", "") or "")[:2048],
		# A Bluesky post's content id, which a quote of it there names.
		"cid": str(quote.get("cid", "") or "")[:200],
		"text": text_cut(text, QUOTE_TEXT),
		"image": image,
		"created": number(quote.get("created", 0)),
	}
	author = quote.get("author")
	if type(author) == "dict":
		clean["author"] = {
			"id": str(author.get("id", "") or "")[:2048],
			"name": str(author.get("name", "") or "")[:200],
			"address": str(author.get("address", "") or "")[:300],
			"avatar": safe_link(str(author.get("avatar", "") or "")),
			"url": safe_link(str(author.get("url", "") or "")),
		}
	return clean

# === Importing follows ===

def link_next(header):
	"""The max_id of the next page a Link header names, or empty."""
	for part in header.split(","):
		if 'rel="next"' not in part:
			continue
		url = part.split("<", 1)[-1].split(">", 1)[0]
		for pair in url.split("?", 1)[-1].split("&"):
			if pair.startswith("max_id="):
				return pair[7:]
	return ""

def import_follows_page(acc, cursor):
	"""A page of the account's follows, each {network, identifier, name}, and
	the cursor for the next page. On Mastodon the cursor carries the account's
	own id, read once, before the page's max_id."""
	if acc["type"] == "mastodon":
		if not cursor:
			me = mochi.account.request(acc["id"], "GET", "v1/accounts/verify_credentials")
			own = str(((me or {}).get("data") or {}).get("id", "") or "")
			if not own:
				return {"items": [], "cursor": ""}
			cursor = own + "|"
		own, _, max_id = cursor.partition("|")
		query = {"limit": "80"}
		if max_id:
			query["max_id"] = max_id
		answer = mochi.account.request(acc["id"], "GET", "v1/accounts/" + own + "/following", query=query)
		items = answer.get("data") if answer and listlike(answer.get("data")) else []
		next = link_next(str(answer.get("link", "") or "")) if answer else ""
		follows = [{"network": "fediverse", "identifier": str(f.get("url") or f.get("uri") or ""), "name": str(f.get("display_name") or f.get("acct") or "")} for f in items if type(f) == "dict"]
		return {"items": follows, "cursor": (own + "|" + next) if next and items else ""}
	query = {"actor": acc.get("identifier", ""), "limit": "100"}
	if cursor:
		query["cursor"] = cursor
	answer = mochi.account.request(acc["id"], "GET", "app.bsky.graph.getFollows", query=query)
	data = answer.get("data") if answer and type(answer.get("data")) == "dict" else {}
	follows = [{"network": "bluesky", "identifier": str(f.get("did", "") or ""), "name": str(f.get("displayName") or f.get("handle") or "")} for f in (data.get("follows") or []) if type(f) == "dict"]
	return {"items": follows, "cursor": str(data.get("cursor", "") or "") if follows else ""}

def follow_source(feed, follow, user_id, acc=None):
	"""One follow as a source of the feed, unless the feed has it already:
	through the hosted account given where the person is on the fediverse,
	else through their web feed. Answers whether a source was added."""
	feed_id = feed["id"]
	if follow["network"] == "bluesky":
		did = follow["identifier"]
		if not did or mochi.db.exists("select 1 from sources where feed=? and type='person/posts' and url=?", feed_id, did):
			return False
		# Through the user's hosted Bluesky account where they have one, so the
		# follow shows on the network (phase 19).
		hosted = acc if acc and hosted_bluesky(acc) else follow_account("", "bluesky")
		if hosted:
			source, _ = person_follow_create(feed, {"id": did, "network": "bluesky"}, hosted, follow["name"], user_id)
			return bool(source)
		person_source_create(feed_id, did, follow["name"], user_id)
		return True
	found = lookup_person(follow["identifier"]) if follow["identifier"] else None
	if not found or found["kind"] == "post":
		return False
	if acc and found["network"] == "fediverse" and found.get("id"):
		if mochi.db.exists("select 1 from sources where feed=? and type='person/posts' and url=?", feed_id, found["id"]):
			return False
		source, _ = person_follow_create(feed, found, acc, follow["name"] or found["name"], user_id)
		return bool(source)
	# Only the servers the app may read are asked. A person whose web feed
	# could only be on one it may not waits for the user to allow it, rather
	# than the refusal ending the import.
	urls = person_feeds(found)
	allowed = [u for u in urls if link_reachable(u)]
	url, result = person_feed(found, allowed)
	if not url:
		refused = [u for u in urls if u not in allowed]
		if refused:
			waiting_add(feed_id, link_server(refused[0]), follow, found)
		return False
	mochi.db.execute("delete from waiting where feed=? and identifier=?", feed_id, follow["identifier"])
	if mochi.db.exists("select 1 from sources where feed=? and url=?", feed_id, url):
		return False
	rss_source_create(feed_id, url, follow["name"] or found["name"], result, user_id)
	return True

def waiting_add(feed_id, server, follow, found):
	"""A person an import could not add yet: their web feed is on a server the
	app may not read until the user allows it."""
	mochi.db.execute("insert into waiting (feed, server, network, identifier, name, created) values (?, ?, ?, ?, ?, ?) on conflict (feed, identifier) do update set server=excluded.server",
		feed_id, server, follow["network"], follow["identifier"], follow["name"] or found["name"], mochi.time.now())

def waiting_servers(feed_id):
	"""The servers people of a feed's imports wait on, each with how many."""
	return [{"server": row["server"], "count": row["count"]} for row in mochi.db.rows("select server, count(*) as count from waiting where feed=? group by server order by min(created)", feed_id)]

def waiting_step(feed, server, user_id):
	"""A step of adding the people who waited on a server, once the app may
	read it: each tried again until the step's budget is spent, the next step
	booked for the rest. Answers (count, more)."""
	if not server or not mochi.permission.check("url:" + server):
		return (0, False)
	deadline = mochi.time.now() + FOLLOWS_BUDGET
	count = 0
	for row in mochi.db.rows("select * from waiting where feed=? and server=? order by created", feed["id"], server):
		if mochi.time.now() >= deadline:
			mochi.schedule.after("schedule_import", {"feed": feed["id"], "kind": "waiting", "server": server}, 2)
			return (count, True)
		mochi.db.execute("delete from waiting where feed=? and identifier=?", feed["id"], row["identifier"])
		if follow_source(feed, {"network": row["network"], "identifier": row["identifier"], "name": row["name"]}, user_id):
			count += 1
	return (count, False)

def action_sources_allow(a):
	"""Add the people of a feed's imports who waited on a server, once the
	user has let the app read it: the first within this request's budget,
	the rest in scheduled steps. Answers how many were added so far, whether
	more follow, and the servers still waited on. Without the grant it is
	refused with the permission named, so the client asks the user for it
	and tries again, as adding a source does."""
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	feed = get_feed(a)
	if not feed or not is_feed_owner(a.user.identity.id, feed):
		a.error.label(403, "errors.access_denied")
		return
	server = a.input("server", "")
	if server:
		mochi.permission.require("url:" + server)
	count, more = waiting_step(feed, server, a.user.identity.id)
	return {"data": {"imported": count, "more": more, "waiting": waiting_servers(feed["id"])}}

def import_follows_step(feed, acc, cursor, user_id):
	"""A step of a follows import: the follows of one page from where the last
	step stopped, each a source, until the step's budget is spent; the next
	step is booked for the rest. The cursor is the page's, then the offset in
	it. Answers (count, more)."""
	page_cursor, _, offset = cursor.partition("#")
	offset = int(offset) if offset and decimal(offset) else 0
	deadline = mochi.time.now() + FOLLOWS_BUDGET
	page = import_follows_page(acc, page_cursor)
	items = page.get("items") or []
	count = 0
	for index in range(offset, len(items)):
		if mochi.time.now() >= deadline:
			mochi.schedule.after("schedule_import", {"feed": feed["id"], "account": acc["id"], "kind": "follows", "cursor": page_cursor + "#" + str(index)}, 2)
			return (count, True)
		if follow_source(feed, items[index], user_id):
			count += 1
	next = page.get("cursor", "") or ""
	if not next:
		return (count, False)
	mochi.schedule.after("schedule_import", {"feed": feed["id"], "account": acc["id"], "kind": "follows", "cursor": next + "#0"}, 2)
	return (count, True)

# === Following on the fediverse (the federation plan, phase 17) ===
#
# A person on the fediverse is followed as one of the user's hosted accounts:
# the Follow goes out from the account, their server accepts it - or waits,
# for a locked account, which the source shows as pending - and from then on
# what they post reaches the inbox addressed to their followers, which core
# routes to the account and hands to activitypub/receive. Each post becomes
# a post of the feed the source belongs to, as an RSS item does: with the
# person's own id as its author, its id on the network, its content warning
# and sensitive flag, its language, its media, its poll, the custom emoji it
# names and, for a boost, who boosted it. A pushed source is never polled;
# its history is the person's outbox, read once when the source is added,
# not news and not published. A hashtag has no push on the fediverse, so it
# is a polled source over a server's tag feed. A user with no hosted account
# follows through the person's web feed as before (phase 13). Replying to a
# followed person's post is a comment on it here that goes out from the
# commenter's hosted account in reply to the original; voting in their poll
# a Note naming the option, to its author alone, as the network has it.

PERSON_HISTORY = 40
FILTER_MAXIMUM = 100
IMPORT_ADDRESSES_MAXIMUM = 5000

def follow_account(wanted, network="fediverse"):
	"""The hosted account on a network a follow goes through: the one named,
	else the user's first; None where the user has none, or named one they
	lack."""
	accounts = [acc for acc in publish_accounts() if acc.get("hosted") and acc.get("type") == network]
	for acc in accounts:
		if wanted and acc["id"] == wanted:
			return acc
	if wanted:
		return None
	return accounts[0] if accounts else None

def bluesky_account(wanted):
	"""An account on Bluesky a feed reads through, hosted or linked: the one
	named, else the user's first hosted one, else their first linked one."""
	accounts = [acc for acc in publish_accounts() if acc.get("type") == "bluesky"]
	for acc in accounts:
		if wanted and acc["id"] == wanted:
			return acc
	if wanted:
		return None
	hosted = [acc for acc in accounts if acc.get("hosted")]
	return hosted[0] if hosted else (accounts[0] if accounts else None)

def person_follow_create(feed, found, acc, name, user_id):
	"""Follow a person as the account and make them a source of the feed,
	with their newest posts as the source's history (not news, not
	published). A fediverse person's posts are then pushed, so the source is
	never polled; a Bluesky person's are polled from the moment the source
	is made. Answers (source, ingested); (None, 0) when the follow could not
	be sent."""
	followed = mochi.account.follow(acc["id"], found["id"])
	if not followed:
		return None, 0
	source_id = mochi.uid()
	now = mochi.time.now()
	next = (now + 300 + 60) if found["network"] == "bluesky" else 0
	mochi.db.execute("insert into sources (id, feed, type, url, name, account, credibility, base, max, interval, next, jitter, changed, fetched) values (?, ?, 'person/posts', ?, ?, ?, 100, 300, 86400, 300, ?, 60, ?, ?)",
		source_id, feed["id"], found["id"], name, acc["id"], next, now, now)
	if next:
		mochi.schedule.after("schedule_sources_poll", {"feed": feed["id"]}, 300)
		ensure_sources_watchdog()
	source = mochi.db.row("select * from sources where id=?", source_id)
	count = 0
	page = mochi.account.posts(found["id"], limit=PERSON_HISTORY, signer=acc["id"])
	if page and listlike(page.get("items")):
		count, _ = ingest_account_items(feed, source, acc, page["items"], user_id, None, found["id"])
	return source, count

def person_followed_elsewhere(acc, actor, except_source):
	"""Whether another feed still follows the person through the account."""
	return mochi.db.exists("select 1 from sources where type='person/posts' and account=? and url=? and id!=?", acc["id"], actor, except_source)

def source_state(source):
	"""What a followed source's follow has come to: following, pending the
	other server's acceptance, or unfollowed - no follow at all, whether the
	other server refused or later dropped it or a block took it. On Bluesky a
	follow needs no acceptance."""
	acc = publish_account(source.get("account", ""))
	if not acc or not acc.get("hosted"):
		return ""
	rows = mochi.account.following(acc["id"], actor=source["url"]) or []
	if not rows:
		return "unfollowed"
	return "following" if number(rows[0].get("accepted", 0)) > 0 else "pending"

def object_url(value):
	"""An object's url property as a safe link: a string, the first of a list,
	or a Link's href."""
	if type(value) == "string":
		return safe_link(value)
	if listlike(value):
		for v in value:
			found = object_url(v)
			if found:
				return found
		return ""
	if type(value) == "dict":
		return safe_link(str(value.get("href", "") or value.get("id", "") or ""))
	return ""

def listlike(value):
	"""Whether a value is a list: core hands a JSON array to Starlark as a
	tuple, a form or a peer as a list."""
	return type(value) in ("list", "tuple")

def object_list(value):
	"""A property that is one object or a list of them, as a list."""
	if listlike(value):
		return list(value)
	if value == None:
		return []
	return [value]

def object_media(note):
	"""A Note's attachments as the media a post shows: each by its address on
	the network, its kind, its description and its blurhash."""
	media = []
	for att in object_list(note.get("attachment")):
		if type(att) != "dict":
			continue
		url = object_url(att.get("url")) or object_url(att.get("href"))
		if not url:
			continue
		kind = str(att.get("mediaType", "") or "")
		if kind.startswith("image/") or str(att.get("type", "")) == "Image":
			media_kind = "image"
		elif kind.startswith("video/") or str(att.get("type", "")) == "Video":
			media_kind = "video"
		elif kind.startswith("audio/") or str(att.get("type", "")) == "Audio":
			media_kind = "audio"
		else:
			media_kind = "file"
		item = {"url": url, "type": media_kind}
		name = str(att.get("name", "") or att.get("summary", "") or "")
		if name:
			item["name"] = name
		if att.get("blurhash"):
			item["blurhash"] = str(att["blurhash"])
		for key in ["width", "height"]:
			if number(att.get(key, 0)) > 0:
				item[key] = number(att[key])
		media.append(item)
	return media

def object_poll(note):
	"""A Question's options with their counts, when it closes and how many
	voted; None for a Note that is not one."""
	if str(note.get("type", "") or "") != "Question":
		return None
	multiple = listlike(note.get("anyOf"))
	options = []
	for option in object_list(note.get("anyOf") if multiple else note.get("oneOf")):
		if type(option) != "dict":
			continue
		replies = option.get("replies") if type(option.get("replies")) == "dict" else {}
		options.append({"name": str(option.get("name", "") or ""), "votes": number(replies.get("totalItems", 0))})
	poll = sanitize_poll({"options": options, "multiple": multiple, "voters": number(note.get("votersCount", 0))})
	if not poll:
		return None
	if note.get("endTime"):
		poll["expires"] = mochi.time.parse(str(note["endTime"])) or 0
	if note.get("closed") and not poll["expires"]:
		poll["expires"] = mochi.time.parse(str(note["closed"])) or mochi.time.now()
	return poll

def object_emoji(note):
	"""The custom emoji a Note's tags name."""
	emoji = []
	for tag in object_list(note.get("tag")):
		if type(tag) != "dict" or str(tag.get("type", "") or "") != "Emoji":
			continue
		icon = tag.get("icon") if type(tag.get("icon")) == "dict" else {}
		url = object_url(icon.get("url"))
		name = str(tag.get("name", "") or "").strip(":")
		if name and url:
			emoji.append({"name": name, "url": url})
	return emoji

def object_visibility(note):
	"""A Note's visibility from its addressing: public when the public is
	addressed, unlisted when only told, followers-only otherwise."""
	if FEDIVERSE_PUBLIC in object_list(note.get("to")) or "as:Public" in object_list(note.get("to")) or "Public" in object_list(note.get("to")):
		return "public"
	if FEDIVERSE_PUBLIC in object_list(note.get("cc")) or "as:Public" in object_list(note.get("cc")) or "Public" in object_list(note.get("cc")):
		return "unlisted"
	return "followers"

def object_direct(note):
	"""Whether a Note is a direct message: addressed to neither the public nor
	anyone's followers. A Note addressed to no one says nothing either way."""
	addresses = [object_id_of(x) for x in object_list(note.get("to")) + object_list(note.get("cc"))]
	if not addresses or object_visibility(note) != "followers":
		return False
	for address in addresses:
		if address.endswith("/followers"):
			return False
	return True

def poll_vote_shaped(note):
	"""Whether a Note has a poll vote's shape: an option's name and no content."""
	return bool(note.get("name")) and not str(note.get("content", "") or "").strip()

def object_author(value):
	"""Who an object is attributed to: its id, or the first of a list -
	PeerTube names the person a video is by, then the channel it is on."""
	if not listlike(value):
		return object_id_of(value)
	for v in value:
		if object_id_of(v):
			return object_id_of(v)
	return ""

# The kinds of object a post on the fediverse is.
FEDIVERSE_POSTS = ("Note", "Article", "Page", "Question", "Video")

def fediverse_item(acc, raw, sender=None):
	"""A post from the fediverse as a sourced item: a Note, Article, Page,
	Question or Video as the person's server gives it, or an Announce of one,
	read as the account. None for anything else, for a reply, and for a post
	whose id is not on its writer's server, which could take the place of the
	post that id names. sender is whom the item comes from - the actor core
	verified for a post in the inbox, or the person whose page of posts it
	is - and a post is theirs only where its writer, read by id, is they: a
	page's Creates are kept by core to the actor by another reading of the
	writer, and one naming two writers would pass it as the sender's. A
	boost's booster is the id of its actor, which core verified or set."""
	if type(raw) != "dict":
		return None
	kind = str(raw.get("type", "") or "")
	note = raw
	booster = None
	if kind == "Announce":
		object_id = object_id_of(raw.get("object"))
		by = object_id_of(raw.get("actor"))
		if not object_id or not by:
			return None
		# An object is its own server's to give: one the booster's server
		# embeds is taken as given only where it is on that server, and any
		# other is read from the server its id names, so a boost cannot put
		# words in another's mouth.
		if type(raw.get("object")) == "dict" and same_host(object_id, by):
			note = raw["object"]
		elif fediverse_readable(object_id):
			note = mochi.account.object.read(acc["id"], object_id)
		else:
			return None
		if type(note) != "dict":
			return None
		if mochi.text.valid(by, "author") and not mochi.text.valid(by, "entity"):
			booster = account_person(by)
			booster["id"] = by
		kind = str(note.get("type", "") or "")
	elif sender != None and object_author(note.get("attributedTo")) != sender:
		return None
	if kind not in FEDIVERSE_POSTS or note.get("inReplyTo"):
		return None
	remote = object_id_of(note)
	actor = object_author(note.get("attributedTo"))
	if not remote or len(remote) > 2000 or not actor or not mochi.text.valid(actor, "author") or mochi.text.valid(actor, "entity") or not same_host(remote, actor):
		mochi.log.debug("Feeds fediverse_item: %s by %s is not a post of a person on their own server", remote, actor)
		return None
	person = account_person(actor)
	person["id"] = actor
	html = mochi.text.clean(str(note.get("content", "") or ""))
	text = strip_html(html)
	title = str(note.get("name", "") or "") if kind in ("Article", "Page", "Video") else ""
	if title:
		text = (title + "\n\n" + text) if text else title
	media = object_media(note)
	image = ""
	for m in media:
		if m["type"] == "image":
			image = m["url"]
			break
	# A video shows its thumbnail, which it names as its icon.
	if not image and kind == "Video":
		for icon in object_list(note.get("icon")):
			if type(icon) == "dict":
				image = object_url(icon.get("url"))
				if image:
					break
	# A warning is one line: one written over several paragraphs is joined.
	warning = " ".join(strip_html(str(note.get("summary", "") or "")).split())
	languages = note.get("contentMap") if type(note.get("contentMap")) == "dict" else {}
	language = ""
	for key in languages:
		if valid_language(str(key)):
			language = str(key).lower()
			break
	quote = object_url(note.get("quote")) or object_url(note.get("quoteUrl")) or object_url(note.get("_misskey_quote"))
	return {
		"remotes": [remote], "guid": remote, "created": fediverse_time(note.get("published")), "text": text, "html": html,
		"link": object_url(note.get("url")) or remote, "image": image, "author": person["name"], "boosted": booster["name"] if booster else "",
		"item": {"id": remote},
		"actor": actor, "person": person, "boost": booster, "remote": remote, "visibility": object_visibility(note),
		"warning": text_fit(warning, WARNING_MAXIMUM), "sensitive": 1 if note.get("sensitive") else 0, "language": language,
		"media": media, "poll": object_poll(note), "emoji": object_emoji(note), "quote": quote,
	}

# === What a followed person sends ===

def followed_source(acc, actor):
	"""The source following a person through the account, or None."""
	return mochi.db.row("select * from sources where type='person/posts' and account=? and url=?", acc["id"], actor)

def followed_sources(acc, actor):
	"""The sources following a person through the account: one for each feed
	that follows them."""
	return mochi.db.rows("select * from sources where type='person/posts' and account=? and url=?", acc["id"], actor)

def sourced_remote(remote, actor):
	"""The posts a person's post on the network became on the user's feeds,
	one for each feed that followed them, its source still there or removed
	with its posts kept. A subscriber's copy of another's post keeps its id
	there too, but is the owner's to change: the owner's own event brings the
	change."""
	if not remote:
		return []
	return [p for p in mochi.db.rows("select * from posts where remote=? and author=?", remote, actor) if owned(p["feed"])]

def followed_received(acc, actor, kind, activity):
	"""An activity by a person feeds follow through the account: their post or
	boost becomes a post of each such feed, their edit and deletion follow
	it, and their move takes the sources with them. Answers whether the
	activity was taken as a followed person's."""
	sources = followed_sources(acc, actor)
	object = activity.get("object")
	mochi.log.debug("Feeds followed_received %s from %s: %d sources", kind, actor, len(sources))
	if kind == "Move":
		target = object_id_of(activity.get("target"))
		if target and mochi.text.valid(target, "author"):
			followed_moved(acc, actor, target)
		return True
	if kind == "Create" and sources and type(object) == "dict" and not object.get("inReplyTo"):
		# A post is its writer's to send, from their own server
		# (fediverse_item): what a followed person sends as another's, under
		# an id on another server, or as anything but a post, such as a boost
		# wrapped as their own post, is dropped, so no post can be made to
		# read as someone else's nor take the place of theirs.
		if str(object.get("type", "") or "") in FEDIVERSE_POSTS:
			followed_post(acc, sources, object, actor)
		return True
	if kind == "Announce" and sources:
		ours, _ = fediverse_target(acc["id"], object_id_of(object))
		if ours:
			return False
		followed_post(acc, sources, activity, actor)
		return True
	if kind == "Update" and type(object) == "dict":
		posts = sourced_remote(object_id_of(object), actor)
		for post in posts:
			followed_updated(acc, post, object)
		return len(posts) > 0
	if kind == "Delete":
		posts = sourced_remote(object_id_of(object), actor)
		for post in posts:
			sourced_post_delete(post)
		return len(posts) > 0
	return False

def followed_post(acc, sources, raw, actor):
	"""A followed person's post or boost as a post of each source's feed, read
	once for them all: only what the actor wrote or boosted."""
	item = account_item(acc, raw, actor)
	if not item:
		return
	for source in sources:
		feed = mochi.db.row("select * from feeds where id=?", source["feed"])
		if feed:
			ingest_account_item(feed, source, acc, item, None)

def followed_updated(acc, post, note):
	"""A followed person's edit of their post, or their poll's new counts,
	applied here and fanned out to the subscribers. An edit naming another
	as the post's writer is dropped, as such a post is (followed_received)."""
	item = fediverse_item(acc, note)
	if not item or item["actor"] != post.get("author"):
		return
	data = json.decode(post.get("data", "") or "{}", None) or {}
	if type(data) != "dict":
		data = {}
	rss = data.get("rss") if type(data.get("rss")) == "dict" else {}
	rss = dict(rss)
	rss.update({"link": item["link"], "html": item["html"], "source": item["author"]})
	if item["image"]:
		rss["image"] = item["image"]
	data["rss"] = rss
	for key in ["person", "media", "poll", "emoji"]:
		if item.get(key):
			data[key] = item[key]
		else:
			data.pop(key, None)
	data = sanitize_post_data(data)
	body = printable("\n\n".join([p for p in [item["text"], item["link"]] if p]))
	edited = fediverse_time(note.get("updated"))
	features = {"visibility": item["visibility"], "warning": item["warning"], "sensitive": item["sensitive"], "language": item["language"]}
	clause, values = features_sql(features)
	mochi.db.execute("update posts set body=?, data=?, updated=?, edited=?, " + clause + " where id=?", *([body, json.encode(data), edited, edited] + values + [post["id"]]))
	mochi.db.commit.fire("posts", "update", post["id"])
	set_feed_updated(post["feed"])
	event = {"post": post["id"], "body": body, "edited": edited, "data": data}
	event.update(features)
	broadcast_event(post["feed"], "post/edit", event, "")

def sourced_post_delete(post):
	"""A post from a source gone from the network: deleted here with what
	hangs off it, and the subscribers told, as the owner's deletion is."""
	post_id, feed_id = post["id"], post["feed"]
	publish_delete(post_id)
	mochi.db.execute("delete from tags where object=?", post_id)
	mochi.db.execute("delete from reactions where post=?", post_id)
	mochi.db.execute("delete from boosts where post=?", post_id)
	for c in mochi.db.rows("select id from comments where post=?", post_id):
		reply_delete(c["id"])
		attachment_clear(c["id"], kind="comment")  # attachment-ok: a post its source withdrew, which followed_received matched to the source
	mochi.db.execute("delete from comments where post=?", post_id)
	mochi.db.execute("delete from post_scores where post=?", post_id)
	mochi.db.execute("delete from votes where post=?", post_id)
	mochi.db.execute("delete from source_posts where post=?", post_id)
	attachment_clear(post_id)  # attachment-ok: a post its source withdrew, which followed_received matched to the source
	mochi.db.execute("delete from posts where id=?", post_id)
	mochi.db.execute("delete from follows where post=?", post_id)
	broadcast_event(feed_id, "post/delete", {"post": post_id}, "")
	broadcast_websocket(feed_id, {"type": "post/delete", "feed": feed_id, "post": post_id, "sender": ""})

def followed_moved(acc, actor, target):
	"""A followed person has moved: every source following them through the
	account follows the new identity, which core has already sent the Follow
	to."""
	person = account_person(target)
	for source in mochi.db.rows("select id, name from sources where type='person/posts' and account=? and url=?", acc["id"], actor):
		mochi.db.execute("update sources set url=?, name=? where id=?", target, person["name"] or source["name"], source["id"])

# === Hashtags ===

def tag_parse(query):
	"""A hashtag on a server, written #tag@host, tag@host or as the server's
	tag page: (base, tag) with base the server's address, or (None, None)."""
	q = query.strip()
	if q.startswith("https://") or q.startswith("http://"):
		scheme, rest = q.split("://", 1)
		parts = rest.split("/")
		if len(parts) >= 3 and parts[1] == "tags":
			return scheme + "://" + parts[0].lower(), parts[2].split("?", 1)[0].split(".", 1)[0]
		return None, None
	if q.startswith("#"):
		q = q[1:]
	if "@" not in q:
		return None, None
	tag, _, host = q.rpartition("@")
	host = host.lower()
	if not tag or not host or "." not in host or " " in q:
		return None, None
	for c in tag.elems():
		if not (c.isalnum() or c == "_"):
			return None, None
	return "https://" + host, tag

def sources_add_tag(a, feed, query, name):
	"""Follow a hashtag on a server through its tag feed, polled as any web
	feed is: no server pushes hashtags."""
	base, tag = tag_parse(query)
	if not base or not tag:
		a.error.label(400, "errors.invalid_hashtag")
		return
	host = base.split("://", 1)[1]
	url = base + "/tags/" + tag + ".rss"
	if mochi.db.exists("select 1 from sources where feed=? and url=?", feed["id"], url):
		a.error.label(400, "errors.source_exists")
		return
	result = mochi.rss.fetch(url, {})
	status = result.get("status", 0)
	if status < 200 or status >= 300 or not (result.get("items") or result.get("title")):
		a.error.label(502, "errors.no_feed_for_tag")
		return
	source, count = rss_source_create(feed["id"], url, name or ("#" + tag + "@" + host), result, a.user.identity.id)
	mochi.db.execute("update sources set type='tag/posts' where id=?", source["id"])
	return {"data": {"source": mochi.db.row("select * from sources where id=?", source["id"]), "ingested": count}}

# === Pins ===

def action_post_pin(a):
	return pin_set(a, True)

def action_post_unpin(a):
	return pin_set(a, False)

def pin_set(a, pinned):
	"""Pin a post of a feed the user owns, or unpin it: shown first, named in
	the featured collection of the accounts it was published to, and told to
	the subscribers."""
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	feed = get_feed(a)
	if not feed or not is_feed_owner(a.user.identity.id, feed):
		a.error.label(403, "errors.access_denied")
		return
	post = mochi.db.row("select * from posts where id=? and feed=?", a.input("post"), feed["id"])
	if not post:
		a.error.label(404, "errors.post_not_found")
		return
	return {"data": {"post": post["id"], "pinned": pin_apply(feed, post, pinned, a.user.identity.id)}}

def pin_apply(feed, post, pinned, user_id):
	"""Pin a post of a feed the owner pins, or unpin it, from here or from an
	app on another network signed in to one of their accounts: told to the
	subscribers, and on a change sent on to the post's copies. Answers the
	time pinned, 0 for none."""
	value = mochi.time.now() if pinned else 0
	changed = (number(post.get("pinned", 0)) > 0) != pinned
	mochi.db.execute("update posts set pinned=? where id=?", value, post["id"])
	mochi.db.commit.fire("posts", "update", post["id"])
	broadcast_event(feed["id"], "post/pin", {"post": post["id"], "pinned": value}, user_id)
	if changed:
		pin_publish(post["id"], pinned)
	return value

def pin_publish(post_id, pinned):
	"""A pin or unpin goes on to the post's copies: on a hosted fediverse
	account an Add to the account's featured collection or a Remove from it,
	on a linked Mastodon account the status pinned or unpinned, and on a
	Bluesky account the profile's pinned post. A boost is not the account's
	own post and cannot be pinned, so is left alone; a refusal, such as
	Mastodon's limit of five pins, is only logged."""
	for row in mochi.db.rows("select account, remote, url from copies where post=? and account!=''", post_id):
		acc = publish_account(row["account"])
		if not acc:
			continue
		if hosted_fediverse(acc):
			# A boost is an Announce, whose page is the post it boosts.
			if row["url"] != row["remote"] or not acc.get("url"):
				continue
			# To the followers, not the public: a pin is no post of the
			# outbox, and Mastodon sends its own the same way.
			mochi.account.activity(acc["id"], {"type": "Add" if pinned else "Remove", "object": row["remote"], "target": acc["url"] + "/featured", "to": [acc["url"] + "/followers"]})
		elif acc["type"] == "mastodon":
			answer = mochi.account.request(acc["id"], "POST", "v1/statuses/" + row["remote"] + ("/pin" if pinned else "/unpin"))
			if not answer or answer.get("status", 0) < 200 or answer.get("status", 0) > 299:
				mochi.log.info("Feeds could not %s the copy of post %s on %s", "pin" if pinned else "unpin", post_id, acc.get("identifier", acc["id"]))
		elif hosted_bluesky(acc):
			# Core writes the profile, pinning the newest of what
			# function_featured names; a core before that has no featured.
			if hasattr(mochi.account, "featured"):
				mochi.account.featured(acc["id"])
		elif acc["type"] == "bluesky":
			pin_bluesky(acc, row["remote"], pinned)

def pin_bluesky(acc, remote, pinned):
	"""A pin or unpin on a linked Bluesky account, whose profile pins one
	post: a pin pins the copy, and an unpin of the copy the profile pins moves
	the pin to the newest other pinned post with a copy there, or takes it
	off. A pin the person made in their Bluesky app is left alone by an
	unpin. The profile record goes back whole, and only if it has not changed
	since it was read."""
	parts = remote.split("/")
	if len(parts) != 5 or parts[0] != "at:" or parts[3] != "app.bsky.feed.post":
		return
	did = parts[2]
	answer = mochi.account.request(acc["id"], "GET", "com.atproto.repo.getRecord", query={"repo": did, "collection": "app.bsky.actor.profile", "rkey": "self"})
	status = answer.get("status", 0) if answer else 0
	data = answer.get("data") if answer and type(answer.get("data")) == "dict" else {}
	if status == 200 and type(data.get("value")) == "dict":
		record, swap = data["value"], str(data.get("cid", "") or "")
	elif status == 400 and data.get("error") == "RecordNotFound":
		record, swap = {"$type": "app.bsky.actor.profile"}, ""
	else:
		mochi.log.info("Feeds could not read the Bluesky profile of %s: %s", acc.get("identifier", acc["id"]), status)
		return
	held = record.get("pinnedPost") if type(record.get("pinnedPost")) == "dict" else {}
	if pinned:
		target = remote
	elif held.get("uri") == remote:
		row = mochi.db.row("select c.remote from copies c join posts p on p.id=c.post where c.account=? and p.pinned>0 and c.remote like ? order by p.pinned desc", acc["id"], "at://" + did + "/app.bsky.feed.post/%")
		target = row["remote"] if row else ""
	else:
		return
	if target:
		reference = bluesky_record_reference(acc, target)
		if not reference:
			mochi.log.info("Feeds could not read the Bluesky post %s to pin it", target)
			return
		record["pinnedPost"] = reference
	elif "pinnedPost" in record:
		record.pop("pinnedPost")
	body = {"repo": did, "collection": "app.bsky.actor.profile", "rkey": "self", "record": record}
	if swap:
		body["swapRecord"] = swap
	answer = mochi.account.request(acc["id"], "POST", "com.atproto.repo.putRecord", body)
	if not answer or answer.get("status", 0) < 200 or answer.get("status", 0) > 299:
		mochi.log.info("Feeds could not %s the copy %s on %s", "pin" if pinned else "unpin", remote, acc.get("identifier", acc["id"]))

def bluesky_record_reference(acc, uri):
	"""A post of the account's own as a record reference {uri, cid}, read
	from its server, which holds it the moment it is written; None when that
	does not answer."""
	parts = uri.split("/")
	answer = mochi.account.request(acc["id"], "GET", "com.atproto.repo.getRecord", query={"repo": parts[2], "collection": parts[3], "rkey": parts[4]})
	data = answer.get("data") if answer and type(answer.get("data")) == "dict" else {}
	if not answer or answer.get("status", 0) != 200 or not data.get("cid"):
		return None
	return {"uri": uri, "cid": str(data["cid"])}

def event_post_pin(e):
	"""A pin or unpin by the owner, as a subscriber takes it."""
	feed_data = feed_by_id(e.user.identity.id, e.header("from"))
	if not feed_data:
		return
	post_id = e.content("post")
	if not mochi.text.valid(post_id, "id"):
		return
	mochi.db.execute("update posts set pinned=? where id=? and feed=?", max(number(e.content("pinned")), 0), post_id, feed_data["id"])
	mochi.db.commit.fire("posts", "update", post_id)

# === Polls ===

def poll_of(post):
	"""A post's poll, or None."""
	data = json.decode(post.get("data", "") or "{}", None) if type(post.get("data")) == "string" else post.get("data")
	if type(data) != "dict":
		return None
	return data.get("poll") if type(data.get("poll")) == "dict" else None

def poll_open(poll):
	expires = number(poll.get("expires", 0))
	return not expires or expires > mochi.time.now()

def poll_options_input(a, poll):
	"""The options a vote names, as indexes, validated against the poll:
	None where invalid."""
	raw = a.inputs("option")
	options = []
	for value in raw:
		if not decimal(value):
			return None
		index = int(value)
		if index < 0 or index >= len(poll["options"]) or index in options:
			return None
		options.append(index)
	if not options or (len(options) > 1 and not poll.get("multiple")):
		return None
	return options

def poll_vote_apply(post, voter, options):
	"""Record a voter's choice on a post the user holds the record of and
	recount: the votes by option and the voters in all. Answers the poll."""
	mochi.db.execute("delete from votes where post=? and voter=?", post["id"], voter)
	now = mochi.time.now()
	for index in options:
		mochi.db.execute("insert or ignore into votes (post, option, voter, created) values (?, ?, ?, ?)", post["id"], index, voter, now)
	return poll_recount(post)

def poll_recount(post):
	"""The poll's counts from the votes held, written to the post and fanned
	out to the subscribers."""
	poll = poll_of(post)
	if not poll:
		return None
	for index in range(len(poll["options"])):
		poll["options"][index]["votes"] = mochi.db.row("select count(*) as n from votes where post=? and option=?", post["id"], index)["n"]
	poll["voters"] = mochi.db.row("select count(distinct voter) as n from votes where post=?", post["id"])["n"]
	poll_write(post, poll)
	broadcast_event(post["feed"], "poll/update", {"post": post["id"], "poll": poll}, "")
	broadcast_websocket(post["feed"], {"type": "post/edit", "feed": post["feed"], "post": post["id"]})
	return poll

def poll_write(post, poll):
	data = json.decode(post.get("data", "") or "{}", None) or {}
	if type(data) != "dict":
		data = {}
	data["poll"] = poll
	mochi.db.execute("update posts set data=? where id=?", json.encode(data), post["id"])
	mochi.db.commit.fire("posts", "update", post["id"])

def action_poll_vote(a):
	"""Vote in a post's poll: on a feed the user owns, recorded and recounted
	here; on a subscribed feed, sent to the owner, who holds the record; on a
	post from another network, sent to its author as the network has it."""
	if not a.user or not a.user.identity or not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return
	result, failure = poll_vote(a.input("feed"), a.input("post"), a.user.identity.id, a.user.identity.name, lambda poll: poll_options_input(a, poll))
	if failure:
		fail(a, failure)
		return
	return {"data": result}

# poll_vote votes in a post's poll with the options choose(poll) picks, or
# None for an invalid choice: on a feed the user owns, recorded and
# recounted here, and a followed person's poll voted in where they are; on a
# subscribed feed, sent to the owner. Answers (result, None) or (None,
# failure).
def poll_vote(feed_input, post_input, user_id, user_name, choose):
	feed = feed_by_id(user_id, feed_input)
	if not feed:
		return None, (404, "errors.feed_not_found")
	if not check_access_user(user_id, feed["id"], "react"):
		return None, (403, "errors.access_denied")
	post = mochi.db.row("select * from posts where id=? and feed=?", post_input, feed["id"])
	poll = poll_of(post) if post else None
	if not poll:
		return None, (404, "errors.no_poll")
	if not poll_open(poll):
		return None, (400, "errors.poll_closed")
	options = choose(poll)
	if options == None:
		return None, (400, "errors.invalid_option")
	if owned(feed["id"]):
		if post.get("remote") and post.get("author") and not mochi.text.valid(post["author"], "entity"):
			# A followed person's poll: the vote goes to them; their Update
			# brings the counts back.
			if not remote_poll_vote(post, options):
				return None, (502, "errors.vote_not_sent")
		poll = poll_vote_apply(post, user_id, options)
	else:
		mochi.db.execute("delete from votes where post=? and voter=?", post["id"], user_id)
		for index in options:
			mochi.db.execute("insert or ignore into votes (post, option, voter, created) values (?, ?, ?, ?)", post["id"], index, user_id, mochi.time.now())
		mochi.message.send({"from": user_id, "to": feed["id"], "service": "feeds", "event": "poll/vote"}, {"post": post["id"], "options": options, "name": user_name})
	return {"post": post["id"], "poll": poll, "voted": options}, None

def remote_poll_vote(post, options):
	"""Our vote in a followed person's poll: a Note naming each chosen option,
	in reply to the Question and addressed to its author alone, from the
	account the source goes through. Answers whether it was sent."""
	source = mochi.db.row("select account from sources where type='person/posts' and url=? and account!='' limit 1", post["author"])
	acc = publish_account(source["account"]) if source else None
	if not acc or not hosted_fediverse(acc):
		return False
	poll = poll_of(post)
	sent = False
	for index in options:
		note = {"type": "Note", "name": poll["options"][index]["name"], "inReplyTo": post["remote"], "to": [post["author"]], "cc": []}
		if mochi.account.object.create(acc["id"], note, key="vote|" + post["id"] + "|" + str(index) + "|" + acc["id"]):
			sent = True
	return sent

def event_poll_vote(e):
	"""A subscriber's vote, as the owner takes it: recorded and recounted."""
	user_id = e.user.identity.id
	feed_data = feed_by_id(user_id, e.header("to"))
	if not feed_data:
		return
	sender = e.header("from")
	post = mochi.db.row("select * from posts where id=? and feed=?", e.content("post"), feed_data["id"])
	poll = poll_of(post) if post else None
	if not poll or not poll_open(poll) or not check_event_access(sender, feed_data["id"], "react"):
		return
	raw = e.content("options")
	if not listlike(raw) or not raw or (len(raw) > 1 and not poll.get("multiple")):
		return
	options = []
	for value in raw:
		# An option's place, a whole number: a fraction would count toward
		# voters while matching no option.
		index = value if type(value) == "int" else -1
		if index < 0 or index >= len(poll["options"]) or index in options:
			return
		options.append(index)
	poll_vote_apply(post, sender, options)

def event_poll_update(e):
	"""The owner's recount, as a subscriber takes it."""
	feed_data = feed_by_id(e.user.identity.id, e.header("from"))
	if not feed_data:
		return
	post = mochi.db.row("select * from posts where id=? and feed=?", e.content("post"), feed_data["id"])
	poll = sanitize_poll(e.content("poll")) if post else None
	if not poll:
		return
	held = poll_of(post)
	if held and len(held["options"]) != len(poll["options"]):
		return
	poll_write(post, poll)

def vote_from_network(acc, post, actor, name):
	"""A follower's vote in a poll the account published: a Note naming the
	option, recorded by their id."""
	poll = poll_of(post)
	if not poll or not poll_open(poll):
		return
	for index in range(len(poll["options"])):
		if poll["options"][index]["name"] == name:
			existing = [row["option"] for row in mochi.db.rows("select option from votes where post=? and voter=?", post["id"], actor)]
			if index in existing:
				return
			if existing and not poll.get("multiple"):
				return
			poll_vote_apply(post, actor, existing + [index])
			return

# === Boosts ===

def post_record(post):
	"""The Bluesky record a post from Bluesky came from, {uri, cid}, or None."""
	data = json.decode(post.get("data", "") or "{}", {})
	record = data.get("record") if type(data) == "dict" else None
	if type(record) != "dict" or not record.get("uri") or not record.get("cid"):
		return None
	return {"uri": str(record["uri"]), "cid": str(record["cid"])}

def like_publish(post, reaction, wanted):
	"""A like of a post from another network goes out from the user's hosted
	account there - the one named, else their first: a like record on
	Bluesky (phase 19), a Like of the post on the fediverse, addressed to its
	author - and any other reaction, or none, takes the like back."""
	if not post.get("remote") or not post.get("author") or mochi.text.valid(post["author"], "entity"):
		return
	record = post_record(post)
	acc = follow_account(wanted, "bluesky" if record else "fediverse")
	if acc:
		like_send(acc, post["id"], post["remote"], post["author"], record, reaction)

def comment_like_publish(comment, reaction, wanted):
	"""A like of a comment from another network goes out as a post's does: a
	like record of the reply on Bluesky, whose content id is read from its
	author's server, or a Like of the note on the fediverse."""
	remote = comment.get("remote", "") or ""
	author = comment.get("subscriber", "") or ""
	if not remote or not author or mochi.text.valid(author, "entity"):
		return
	acc = follow_account(wanted, "bluesky" if remote.startswith("at://") else "fediverse")
	if not acc:
		return
	record = None
	if acc["type"] == "bluesky" and reaction == "like":
		if mochi.db.exists("select 1 from likes where object=? and account=?", comment["id"], acc["id"]):
			return
		parts = remote[len("at://"):].split("/")
		if len(parts) != 3 or parts[1] != "app.bsky.feed.post":
			return
		quote = mochi.url.quote("https://bsky.app/profile/" + parts[0] + "/post/" + parts[2])
		if not quote or quote.get("id") != remote or not quote.get("cid"):
			return
		record = {"uri": remote, "cid": str(quote["cid"])}
	like_send(acc, comment["id"], remote, author, record, reaction)

def like_send(acc, id, remote, author, record, reaction):
	"""Send or take back a like, from the account, of a post or a comment from
	another network, kept in likes by its id here: on Bluesky a like record of
	record, its {uri, cid}; on the fediverse a Like of remote, addressed to
	author."""
	existing = mochi.db.row("select remote from likes where object=? and account=?", id, acc["id"])
	if reaction == "like" and not existing:
		if acc["type"] == "bluesky":
			if not record:
				return
			result = mochi.account.object.create(acc["id"], {"$type": "app.bsky.feed.like", "subject": record}, key="like|" + id + "|" + acc["id"])
		else:
			result = mochi.account.activity(acc["id"], {"type": "Like", "object": remote, "to": [author]})
		if result and result.get("id"):
			mochi.db.execute("insert or replace into likes (object, account, remote, created) values (?, ?, ?, ?)", id, acc["id"], str(result["id"]), mochi.time.now())
	elif reaction != "like" and existing:
		if acc["type"] == "bluesky":
			mochi.account.object.delete(acc["id"], existing["remote"])
		else:
			mochi.account.activity(acc["id"], {"type": "Undo", "object": {"id": existing["remote"], "type": "Like", "actor": acc.get("url", ""), "object": remote}, "to": [author]})
		mochi.db.execute("delete from likes where object=? and account=?", id, acc["id"])

def action_post_boost(a):
	"""Boost a post from another network from one of the user's hosted
	accounts: an Announce of the original on the fediverse, a repost record
	on Bluesky, which credits its author and copies nothing (decision 30),
	recorded as a copy of the post."""
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	feed = get_feed(a)
	if not feed or not is_feed_owner(a.user.identity.id, feed):
		a.error.label(403, "errors.access_denied")
		return
	post = mochi.db.row("select * from posts where id=? and feed=?", a.input("post"), feed["id"])
	if not post:
		a.error.label(404, "errors.post_not_found")
		return
	result, failure = post_boost(feed, post, a.input("account", ""))
	if failure:
		fail(a, failure)
		return
	return {"data": result}

# post_boost boosts a post from another network from the hosted account
# named, else the user's first on its network, recorded as a copy of the
# post. Answers ({copies}, None) or (None, failure).
def post_boost(feed, post, wanted):
	if not post.get("remote") or not post.get("author") or mochi.text.valid(post["author"], "entity"):
		return None, (400, "errors.not_from_network")
	record = post_record(post)
	network = "bluesky" if record else "fediverse"
	acc = follow_account(wanted, network)
	if not acc:
		return None, (404, "errors.account_not_found")
	if mochi.db.exists("select 1 from copies where post=? and account=?", post["id"], acc["id"]):
		return {"copies": copies_present(post["id"])}, None
	person = account_person(post["author"])
	result = publish_announce(acc, {"remote": post["remote"], "network": network, "name": person["name"], "link": "", "item": record or {"id": post["remote"]}, "created": post["created"]})
	if not result:
		return None, (502, "errors.boost_not_sent")
	copy_record(feed["id"], post["id"], acc, result)
	return {"copies": copies_present(post["id"])}, None

def action_post_unboost(a):
	"""Take a boost back: the Announce is undone and the copy forgotten."""
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	feed = get_feed(a)
	if not feed or not is_feed_owner(a.user.identity.id, feed):
		a.error.label(403, "errors.access_denied")
		return
	post = mochi.db.row("select * from posts where id=? and feed=?", a.input("post"), feed["id"])
	if not post:
		a.error.label(404, "errors.post_not_found")
		return
	result, failure = post_unboost(post, a.input("account", ""))
	if failure:
		fail(a, failure)
		return
	return {"data": result}

# post_unboost takes a boost of a post back from the hosted account named,
# else the user's first on its network. Answers ({copies}, None) or (None,
# failure).
def post_unboost(post, wanted):
	acc = follow_account(wanted, "bluesky" if post_record(post) else "fediverse")
	if not acc:
		return None, (404, "errors.post_not_found")
	row = mochi.db.row("select remote from copies where post=? and account=?", post["id"], acc["id"])
	if row:
		mochi.account.object.delete(acc["id"], row["remote"])
		mochi.db.execute("delete from copies where post=? and account=?", post["id"], acc["id"])
	return {"copies": copies_present(post["id"])}, None

# === Keyword filters ===

def filters_feed(a):
	"""The feed a filter belongs to: one the user owns or subscribes to."""
	if not a.user or not a.user.identity or not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return None
	feed = get_feed(a)
	if not feed or not check_access(a, feed["id"], "view"):
		a.error.label(404, "errors.feed_not_found")
		return None
	return feed

def action_filters_list(a):
	feed = filters_feed(a)
	if not feed:
		return
	return {"data": {"filters": mochi.db.rows("select id, phrase, created from filters where feed=? order by created", feed["id"])}}

def action_filters_add(a):
	feed = filters_feed(a)
	if not feed:
		return
	phrase = (a.input("phrase") or "").strip()
	if not phrase or len(phrase) > FILTER_MAXIMUM or not mochi.text.valid(phrase, "line"):
		a.error.label(400, "errors.invalid_phrase")
		return
	if mochi.db.exists("select 1 from filters where feed=? and lower(phrase)=lower(?)", feed["id"], phrase):
		return {"data": {"filters": mochi.db.rows("select id, phrase, created from filters where feed=? order by created", feed["id"])}}
	mochi.db.execute("insert into filters (id, feed, phrase, created) values (?, ?, ?, ?)", mochi.uid(), feed["id"], phrase, mochi.time.now())
	return {"data": {"filters": mochi.db.rows("select id, phrase, created from filters where feed=? order by created", feed["id"])}}

def action_filters_remove(a):
	feed = filters_feed(a)
	if not feed:
		return
	if not mochi.db.exists("select 1 from filters where id=? and feed=?", a.input("filter"), feed["id"]):
		a.error.label(404, "errors.filter_not_found")
		return
	mochi.db.execute("delete from filters where id=? and feed=?", a.input("filter"), feed["id"])
	return {"data": {"filters": mochi.db.rows("select id, phrase, created from filters where feed=? order by created", feed["id"])}}

# === Importing a follow list ===

def import_addresses(text):
	"""The addresses in a Mastodon export of follows (following_accounts.csv:
	"Account address,Show boosts,Notify on new posts,Languages"), or one
	address a line."""
	addresses = []
	seen = {}
	for line in text.replace("\r", "").split("\n"):
		field = line.split(",", 1)[0].strip().strip('"')
		if not field or field.lower() == "account address" or " " in field:
			continue
		if field not in seen:
			seen[field] = True
			addresses.append(field)
		if len(addresses) >= IMPORT_ADDRESSES_MAXIMUM:
			break
	return addresses

def action_sources_import(a):
	"""Follow everyone in a Mastodon export of follows into the feed, as
	sources: the first within this request's budget, the rest in scheduled
	steps. Answers how many were added so far and whether more follow."""
	if not a.user:
		a.error.label(401, "errors.not_logged_in")
		return
	feed = get_feed(a)
	if not feed or not is_feed_owner(a.user.identity.id, feed):
		a.error.label(403, "errors.access_denied")
		return
	addresses = import_addresses(a.input("addresses") or "")
	if not addresses:
		a.error.label(400, "errors.no_addresses")
		return
	acc = follow_account(a.input("account", ""))
	import_id = mochi.uid()
	mochi.db.execute("insert into imports (id, feed, account, addresses, position, created) values (?, ?, ?, ?, 0, ?)", import_id, feed["id"], acc["id"] if acc else "", json.encode(addresses), mochi.time.now())
	count, more = import_file_step(import_id, a.user.identity.id)
	return {"data": {"imported": count, "more": more, "total": len(addresses), "waiting": waiting_servers(feed["id"])}}

def import_file_step(import_id, user_id):
	"""A step of a follow list import: the addresses from where the last step
	stopped, each a source, until the step's budget is spent; the next step
	is booked for the rest. Answers (count, more)."""
	row = mochi.db.row("select * from imports where id=?", import_id)
	if not row:
		return (0, False)
	feed = mochi.db.row("select * from feeds where id=?", row["feed"])
	addresses = json.decode(row["addresses"], None) or []
	if not feed or type(addresses) != "list":
		mochi.db.execute("delete from imports where id=?", import_id)
		return (0, False)
	acc = publish_account(row["account"]) if row["account"] else None
	deadline = mochi.time.now() + FOLLOWS_BUDGET
	count = 0
	position = row["position"]
	while position < len(addresses):
		if mochi.time.now() >= deadline:
			mochi.db.execute("update imports set position=? where id=?", position, import_id)
			mochi.schedule.after("schedule_import", {"feed": feed["id"], "kind": "file", "import": import_id}, 2)
			return (count, True)
		if follow_source(feed, {"network": "fediverse", "identifier": str(addresses[position]), "name": ""}, user_id, acc):
			count += 1
		position += 1
	mochi.db.execute("delete from imports where id=?", import_id)
	return (count, False)

# === People the user knows ===

def known_feeds(person):
	"""The web feeds a contact's fediverse account may be followed as, the
	same addresses following them tries: from the address the lookup gave,
	else the handle as written, and the profile page where it is known."""
	if person.get("network") != "fediverse":
		return []
	address = str(person.get("address", "") or person.get("handle", "") or "")
	parts = address.lstrip("@").split("@")
	if len(parts) != 2 or not parts[0] or "." not in parts[1] or "/" in address:
		return []
	return person_feeds({"host": parts[1].lower(), "username": parts[0], "url": str(person.get("page", "") or "")})

def action_people(a):
	"""The user's contacts with a handle on another network, for the search
	page to offer as people to follow: each with whether a feed follows them
	already."""
	if not a.user or not a.user.identity or not a.user.identity.id:
		a.error.label(401, "errors.not_logged_in")
		return
	people = mochi.service.call("people", "handles", a.user.identity.id) or []
	out = []
	for person in people:
		if type(person) != "dict":
			continue
		identifier = str(person.get("id", "") or "")
		followed = bool(identifier) and mochi.db.exists("select 1 from sources where type='person/posts' and url=?", identifier)
		# A person followed with no account of the user's on their network is
		# a web feed, known by its address: the feed's title is the account's
		# name, which need not be the contact's, and another feed may share it.
		urls = known_feeds(person)
		if not followed and urls:
			followed = mochi.db.exists("select 1 from sources where type='rss' and url in (" + ",".join(["?"] * len(urls)) + ")", *urls)
		entry = dict(person)
		entry["followed"] = followed
		out.append(entry)
	return {"data": {"people": out}}
