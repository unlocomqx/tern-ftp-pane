local lftp = require("./lib/lftp")

local q, qp = lftp.q, lftp.qp

local LIST_TIMEOUT = 45000
local XFER_TIMEOUT = 30 * 60 * 1000
local POLL_MS = 2000
local DEFAULT_EXCLUDE = ".git/, .idea/, .vscode/, node_modules/, .DS_Store"

local FIELDS = {
	{ id = "name", wide = true, label = "Name", hint = "Shown in the host list" },
	{ id = "host", label = "Host", mono = true },
	{ id = "port", label = "Port", hint = "Blank: 22 for SFTP, 21 for FTP and FTPS", mono = true },
	{ id = "user", label = "Username", mono = true },
	{ id = "password", label = "Password", secret = true },
	{ id = "remote", wide = true, label = "Remote folder", hint = "Blank: the login folder", mono = true },
	{ id = "local", wide = true, label = "Local folder", hint = "Mapped to the remote folder for sync and upload on save", mono = true },
	{ id = "exclude", wide = true, label = "Exclude", hint = "Comma-separated globs that sync and upload on save skip", mono = true },
}

local pwcache: { [string]: string } = {}

---------------------------------------------------------------- storage

local function load_hosts(): { any }
	local ok, v = pcall(tern.kv.get, "hosts")
	if ok and type(v) == "table" then
		return v
	end
	return {}
end

local function save_hosts(hosts: { any })
	tern.kv.set("hosts", tern.json.array(hosts))
end

local function new_id(): string
	local n = (tern.kv.get("seq") or 0) + 1
	tern.kv.set("seq", n)
	return "h" .. tostring(n) .. "-" .. tostring(math.floor(tern.now()) % 100000)
end

local function find_host(hosts, id)
	for i, h in hosts do
		if h.id == id then
			return h, i
		end
	end
	return nil, nil
end

---------------------------------------------------------------- paths

local function trim(s: string): string
	return string.match(s or "", "^%s*(.-)%s*$") or ""
end

local function home(): string
	return tern.getenv("HOME") or ""
end

local function expand_local(p: string): string
	p = trim(p)
	if p == "~" then
		return home()
	elseif string.sub(p, 1, 2) == "~/" then
		return home() .. string.sub(p, 2)
	end
	return (string.gsub(p, "/+$", ""))
end

local function rroot(h): string
	local r = trim(h.remote or "")
	if r == "" then
		return "~"
	end
	if #r > 1 then
		r = string.gsub(r, "/+$", "")
	end
	return r
end

local function join(a: string, b: string): string
	if b == "" then
		return a
	end
	if string.sub(a, -1) == "/" then
		return a .. b
	end
	return a .. "/" .. b
end

local function parent(p: string): string
	if p == "/" or p == "~" then
		return p
	end
	local up = string.match(p, "^(.*)/[^/]+/?$")
	if up == nil then
		return p
	end
	if up == "" then
		return "/"
	end
	return up
end

-- A typed address: absolute, ~-relative or relative to `cwd`; "." and ".." folded.
local function resolve(cwd: string, input: string): string
	local p = string.match(input, "^%s*(.-)%s*$") or ""
	if p == "" then
		return cwd
	end
	local first = string.sub(p, 1, 1)
	if first ~= "/" and first ~= "~" then
		p = join(cwd, p)
	end
	local base = if string.sub(p, 1, 1) == "/" then "/" else "~"
	local rest = if base == "/" then string.sub(p, 2) else string.gsub(p, "^~/?", "")
	local parts = {}
	for seg in string.gmatch(rest, "[^/]+") do
		if seg == ".." then
			if #parts > 0 then
				table.remove(parts)
			elseif base == "~" then
				return p
			end
		elseif seg ~= "." then
			table.insert(parts, seg)
		end
	end
	if #parts == 0 then
		return base
	end
	return (if base == "/" then "/" else "~/") .. table.concat(parts, "/")
end

local function dirname(p: string): string
	return string.match(p, "^(.*)/[^/]*$") or "."
end

local function basename(p: string): string
	return string.match(p, "([^/]+)/?$") or p
end

-- The path of `p` under `root`, "" for the root itself, nil outside it.
local function under(p: string, root: string): string?
	if p == root then
		return ""
	end
	local prefix = if string.sub(root, -1) == "/" then root else root .. "/"
	if string.sub(p, 1, #prefix) == prefix then
		return string.sub(p, #prefix + 1)
	end
	return nil
end

local function local_root(h): string?
	local l = expand_local(h["local"] or "")
	if l == "" then
		return nil
	end
	return l
end

local function local_for(h, remote: string): string?
	local lr = local_root(h)
	local rel = under(remote, rroot(h))
	if rel and (rel == ".." or string.find(rel, "^%.%./") or string.find(rel, "/%.%./") or string.find(rel, "/%.%.$")) then
		return nil
	end
	if lr and rel then
		return join(lr, rel)
	end
	return nil
end

local function remote_for(h, path: string): string?
	local lr = local_root(h)
	if not lr then
		return nil
	end
	local rel = under(path, lr)
	if rel and rel ~= "" then
		return join(rroot(h), rel)
	end
	return nil
end

local function scratch_dir(h): string
	return tern.plugin.data .. "/edit/" .. h.id
end

local function scratch_for(h, remote: string): string
	local clean = string.gsub(remote, "^~", "home")
	clean = string.gsub(clean, "^/+", "")
	return join(scratch_dir(h), clean)
end

local function excludes(h): { string }
	local out = {}
	for g in string.gmatch(h.exclude or DEFAULT_EXCLUDE, "[^,]+") do
		g = trim(g)
		if g ~= "" then
			table.insert(out, g)
		end
	end
	return out
end

local function excluded(h, rel: string): boolean
	for _, g in excludes(h) do
		local dir = string.match(g, "^(.-)/$")
		if dir then
			if rel == dir or string.sub(rel, 1, #dir + 1) == dir .. "/" or string.find(rel, "/" .. dir .. "/", 1, true) then
				return true
			end
		elseif basename(rel) == g then
			return true
		end
	end
	return false
end

local function exclude_args(h): string
	local parts = {}
	for _, g in excludes(h) do
		table.insert(parts, "--exclude-glob " .. q(g))
	end
	return table.concat(parts, " ")
end

---------------------------------------------------------------- formatting

local function human(n: number?): string
	if not n then
		return ""
	end
	local units = { "B", "KB", "MB", "GB", "TB" }
	local i = 1
	local v = n
	while v >= 1024 and i < #units do
		v /= 1024
		i += 1
	end
	if i == 1 then
		return string.format("%d B", v)
	end
	return string.format("%.1f %s", v, units[i])
end

local function when(t: number?): string
	if not t then
		return ""
	end
	if not (os and os.date) then
		return tostring(t)
	end
	local ok, s = pcall(os.date, "%Y-%m-%d %H:%M", t)
	return if ok then s else tostring(t)
end

local function ago(t: number?): string
	if not t then
		return "Never"
	end
	local d = os.time() - t
	if d < 60 then
		return "Just now"
	elseif d < 3600 then
		return (d // 60) .. "m ago"
	elseif d < 86400 then
		return (d // 3600) .. "h ago"
	elseif d < 86400 * 30 then
		return (d // 86400) .. "d ago"
	end
	local ok, s = pcall(os.date, "%Y-%m-%d", t)
	return if ok then s else ""
end

local function addr(h): string
	local port = h.port and (":" .. tostring(h.port)) or ""
	return string.format("%s://%s@%s%s", h.proto, h.user or "", h.host or "", port)
end

local function short_local(p: string?): string
	if not p or p == "" then
		return "—"
	end
	local hm = home()
	if hm ~= "" and string.sub(p, 1, #hm) == hm then
		return "~" .. string.sub(p, #hm + 1)
	end
	return p
end

---------------------------------------------------------------- state helpers

local function running(pane: number): boolean
	for _, p in tern.pane.list() do
		if p.pane == pane then
			return true
		end
	end
	return false
end

local function alive(st): boolean
	return not st.stopped and running(st.cx.pane)
end

local function log(st, line: string)
	for l in string.gmatch(line, "[^\r\n]+") do
		if not string.find(l, "^%s*%d+%s+<%-?%d+>%s") then
			table.insert(st.log, l)
		end
	end
	while #st.log > 300 do
		table.remove(st.log, 1)
	end
end

local function status(st, msg: string?, tone: string?)
	st.msg = msg
	st.tone = tone
end

local function with_pw(h, cb: (string?) -> ())
	if pwcache[h.id] ~= nil then
		cb(pwcache[h.id])
		return
	end
	lftp.secret_get(h.id, function(pw)
		pwcache[h.id] = pw or ""
		cb(pw)
	end)
end

-- A yes/no the window asks; `run` or `cancel` follows the answer.
local function ask(st, title: string, confirm: string, run: () -> (), cancel: (() -> ())?, message: string?)
	st.askRev = (st.askRev or 0) + 1
	st.ask = { rev = st.askRev, title = title, message = message, confirm = confirm, run = run, cancel = cancel }
	st.cx:render()
end

-- lftp.run, but an unknown SFTP host key asks to trust it and retries.
local keywait: { [string]: { () -> () } } = {}

local function run(st, h, pw: string?, cmds: { string }, timeout: number, cb: (any) -> (), on_out: ((string) -> ())?): any
	local cur
	local stopped = false
	local proxy = {
		stop = function()
			stopped = true
			if cur then
				cur.stop()
			end
		end,
	}
	cur = lftp.run(h, pw, cmds, timeout, function(r)
		if not r.hostkey or not alive(st) then
			cb(r)
			return
		end
		local id = h.proto .. "://" .. h.host .. ":" .. tostring(h.port or 22)
		local function retry(trusted: boolean)
			if trusted and not stopped then
				cur = lftp.run(h, pw, cmds, timeout, cb, on_out)
			else
				cb(r)
			end
		end
		if keywait[id] then
			table.insert(keywait[id], retry)
			return
		end
		keywait[id] = { retry }
		local function finish(trusted: boolean, msg: string?)
			local waiting = keywait[id] or {}
			keywait[id] = nil
			if msg then
				r.message = msg
			end
			for _, f in waiting do
				f(trusted)
			end
		end
		lftp.check_key(h, function(info)
			if not alive(st) then
				finish(false)
			elseif info.changed then
				finish(false, "Host key changed for " .. h.host .. ". Check with the server admin, then remove the old key from " .. info.changed)
			elseif not info.lines then
				finish(false)
			else
				ask(st, "Trust " .. h.host .. "?", "Trust", function()
					if lftp.trust(info.lines) then
						finish(true)
					else
						finish(false, "Couldn't save the host key")
					end
				end, function()
					finish(false, "Host key not trusted")
				end, "First connection to this server. Check its key fingerprint:\n" .. (info.fingerprint or "unknown"))
			end
		end)
	end, on_out)
	return proxy
end

-- Transfers in flight: the file lftp is on, how many so far, and for a
-- download of known size, how far the local copy has grown.
local function xfer_tick(st, x)
	if x.done or not alive(st) then
		return
	end
	local f = x.current and x.meta[x.current]
	if f and f.size and f.size > 0 then
		local tmp = dirname(f.dest) .. "/.in." .. basename(f.dest)
		tern.process.run({ "/usr/bin/stat", "-f", "%z", tmp }, { timeout_ms = 2000 }, function(r)
			local n = tonumber(string.match(r.stdout or "", "%d+"))
			if n and not x.done then
				x.pct = math.min(99, math.floor(n * 100 / f.size))
			end
		end)
	else
		x.pct = nil
	end
	st.cx:render()
	tern.timer(1000, function()
		xfer_tick(st, x)
	end)
end

local function xfer_text(x): string
	local parts = { x.label }
	local cur = x.current
	if cur and (x.label == "Downloading " .. cur or x.label == "Opening " .. cur or x.label == "Uploading " .. cur) then
		if x.pct then
			parts[1] ..= " " .. x.pct .. "%"
		end
	elseif x.current then
		table.insert(parts, x.current .. (if x.pct then " " .. x.pct .. "%" else ""))
	end
	if x.files > 1 then
		table.insert(parts, x.files .. " files")
	end
	local secs = math.floor((tern.now() - x.started) / 1000)
	if secs >= 1 then
		table.insert(parts, if secs < 60 then secs .. "s" else string.format("%dm %02ds", secs // 60, secs % 60))
	end
	return table.concat(parts, " · ")
end

-- Runs lftp commands for the connected host, tracking a busy label.
-- `meta` maps a file name lftp reports to its local path and size, which
-- turns a transfer into one that shows progress and can be stopped.
local function job(st, label: string, cmds: { string }, timeout: number, done: ((any) -> ())?, meta: { [string]: any }?)
	local c = st.conn
	if not c then
		return
	end
	local h = c.h
	st.jobs += 1
	st.active[label] = (st.active[label] or 0) + 1
	status(st, label .. "…", "pending")
	local x
	if meta then
		st.xferRev = (st.xferRev or 0) + 1
		x = { id = tostring(st.xferRev), label = label, meta = meta, files = 0, started = tern.now() }
		st.xfers[x.id] = x
	end
	st.cx:render()
	with_pw(h, function(pw)
		local handle = run(st, h, pw, cmds, timeout, function(r)
			st.jobs -= 1
			st.active[label] = (st.active[label] or 1) - 1
			if st.active[label] <= 0 then
				st.active[label] = nil
			end
			if x then
				x.done = true
				st.xfers[x.id] = nil
			end
			if not alive(st) then
				return
			end
			if r.out ~= "" and label ~= "Listing" then
				log(st, r.out)
			end
			if r.cancelled then
				status(st, label .. ": stopped", "warning")
			elseif not r.ok then
				log(st, r.err)
				status(st, label .. " failed: " .. r.message, "error")
			else
				status(st, label .. ": done", "success")
			end
			if done then
				done(r)
			end
			st.cx:render()
		end, if x then function(line)
			local name = string.match(line, "^Transferring file `(.*)'$")
			if name then
				x.current = name
				x.files += 1
				x.pct = nil
			end
		end else nil)
		if x then
			x.handle = handle
			xfer_tick(st, x)
		end
	end)
end

local function stop_xfer(st, id: string)
	local x = st.xfers[id]
	if x and x.handle then
		x.handle.stop()
	end
end

---------------------------------------------------------------- remote actions

local function list(st, dir: string)
	local c = st.conn
	if not c then
		return
	end
	c.loading = true
	job(st, "Listing", { "cd " .. qp(dir), lftp.LIST }, LIST_TIMEOUT, function(r)
		c.loading = false
		if r.ok then
			c.cwd = dir
			c.entries = lftp.parse_list(r.out)
			c.err = nil
			c.sel = nil
			status(st, string.format("%d %s in %s", #c.entries, if #c.entries == 1 then "item" else "items", dir), nil)
			st.cx:save()
		else
			c.err = r.message
		end
	end)
end

local function entry(st, name: string)
	local c = st.conn
	if not c then
		return nil
	end
	for _, e in c.entries do
		if e.name == name then
			return e
		end
	end
	return nil
end

-- Notes how each file looks right after a download, so upload on save can tell
-- the download itself from an edit made a moment later.
local function mark_downloaded(c, files, cb: () -> ())
	if #files == 0 then
		cb()
		return
	end
	local argv = { "/usr/bin/stat", "-f", "%Fm %z %N" }
	for _, f in files do
		table.insert(argv, f[1])
	end
	local ok = pcall(function()
		tern.process.run(argv, { timeout_ms = 10000 }, function(r)
			for sig, path in string.gmatch(r.stdout or "", "(%S+ %d+) ([^\r\n]+)") do
				c.fetched[path] = sig
			end
			cb()
		end)
	end)
	if not ok then
		cb()
	end
end

local function batch_label(verb: string, es): string
	if #es == 1 then
		return verb .. " " .. es[1].name
	end
	return verb .. " " .. #es .. " items"
end

-- What each remote file looked like when you last downloaded or uploaded it,
-- so an upload can tell whether someone changed it on the server since.
local function known_all(h): { [string]: any }
	local ok, v = pcall(tern.kv.get, "known:" .. h.id)
	if ok and type(v) == "table" then
		return v
	end
	return {}
end

local function known_put(h, recs: { [string]: any })
	if next(recs) == nil then
		return
	end
	local k = known_all(h)
	for r, v in recs do
		k[r] = v
	end
	tern.kv.set("known:" .. h.id, k)
end

local STAT = 'recls -1d --classify -s --block-size=1 --date "--time-style=+<%s>"'

local function parse_stat(text: string?): { [string]: any }
	local out = {}
	for line in string.gmatch(text or "", "[^\n]+") do
		local size, t, name = string.match(line, "^%s*(%d+)%s+<(%-?%d+)>%s(.+)$")
		if size and name then
			name = string.gsub(name, "[@*=|]$", "")
			out[name] = { s = tonumber(size), t = tonumber(t) }
		end
	end
	return out
end

-- Uploads one file and prints how it looks on the server. Both run in one
-- session: looking later could take someone else's change for this upload.
local function put_cmds(cmds: { string }, from: string, to: string)
	table.insert(cmds, "put " .. q(from) .. " -o " .. qp(to))
	table.insert(cmds, "set cmd:fail-exit no")
	table.insert(cmds, STAT .. " " .. qp(to))
	table.insert(cmds, "set cmd:fail-exit yes")
end

local function remote_stat(h, paths: { string }, cb: ({ [string]: any }) -> ())
	with_pw(h, function(pw)
		local args = {}
		for _, p in paths do
			table.insert(args, qp(p))
		end
		lftp.run(h, pw, { "set cmd:fail-exit no", STAT .. " " .. table.concat(args, " ") }, LIST_TIMEOUT, function(r)
			cb(parse_stat(r.out))
		end)
	end)
end

-- Runs `go` unless a file in `pairs_` changed on the server since you last
-- had it; then asks first (the host's "Warn before overwriting" setting).
local function guard_then(st, h, pairs_: { { string } }, go: () -> (), cancel: (() -> ())?)
	if h.guard == false or #pairs_ == 0 then
		go()
		return
	end
	local base = known_all(h)
	local check = {}
	for _, p in pairs_ do
		if base[p[2]] then
			table.insert(check, p[2])
		end
	end
	if #check == 0 then
		go()
		return
	end
	remote_stat(h, check, function(now)
		if not alive(st) then
			return
		end
		local changed = {}
		for _, r in check do
			local b, n = base[r], now[r]
			if n and (n.s ~= b.s or n.t ~= b.t) then
				table.insert(changed, basename(r))
			end
		end
		if #changed == 0 then
			go()
			return
		end
		local what = if #changed == 1 then changed[1] else #changed .. " files"
		ask(st, what .. " changed on the server since you last downloaded it. Overwrite it with your local copy?", "Overwrite", go, function()
			status(st, "Upload skipped: " .. what .. " changed on the server", "warning")
			if cancel then
				cancel()
			end
		end)
	end)
end

local function download(st, es, open_after: boolean)
	local c = st.conn
	local h = c.h
	local cmds, files, meta = {}, {}, {}
	for _, e in es do
		local remote = join(c.cwd, e.name)
		local dest = local_for(h, remote)
		if not dest then
			if e.kind == "dir" then
				status(st, "Set a local folder for this host to download folders", "warning")
				return
			end
			dest = scratch_for(h, remote)
		end
		if e.kind == "dir" then
			pcall(tern.fs.mkdir, dest)
			table.insert(cmds, "mirror --verbose=1 " .. exclude_args(h) .. " " .. qp(remote) .. " " .. q(dest))
		else
			pcall(tern.fs.mkdir, dirname(dest))
			table.insert(cmds, "echo " .. q("Transferring file `" .. e.name .. "'"))
			table.insert(cmds, "get " .. qp(remote) .. " -o " .. q(dest))
			meta[e.name] = { dest = dest, size = e.size }
			table.insert(files, { dest, remote, if e.size and e.mtime then { s = e.size, t = e.mtime } else nil })
		end
	end
	if #cmds == 0 then
		return
	end
	open_after = open_after and #es == 1 and #files == 1
	local incoming = {}
	for _, f in files do
		table.insert(incoming, f[1])
	end
	for _, e in es do
		if e.kind == "dir" then
			local d = local_for(h, join(c.cwd, e.name))
			if d then
				table.insert(incoming, d .. "/")
			end
		end
	end
	for _, p in incoming do
		c.incoming[p] = (c.incoming[p] or 0) + 1
	end
	local function finish(r)
		for _, p in incoming do
			c.incoming[p] = (c.incoming[p] or 1) - 1
			if c.incoming[p] <= 0 then
				c.incoming[p] = nil
			end
		end
		if #files < #incoming then
			pcall(tern.fs.write, c.stamp, "")
		end
		if not r.ok then
			for _, f in files do
				local tmp = dirname(f[1]) .. "/.in." .. basename(f[1])
				if tern.fs.exists(tmp) then
					pcall(tern.fs.remove, tmp)
				end
			end
			return
		end
		local recs = {}
		for _, f in files do
			if under(f[1], scratch_dir(h)) then
				c.scratch[f[1]] = f[2]
			end
			if f[3] then
				recs[f[2]] = f[3]
			end
		end
		known_put(h, recs)
		if open_after then
			st.cx:open(files[1][1])
			if not h.auto then
				status(st, "Opened " .. es[1].name .. ". Turn on Upload on save in the host's settings to send edits back", nil)
			end
		end
	end
	job(st, batch_label(if open_after then "Opening" else "Downloading", es), cmds, XFER_TIMEOUT, function(r)
		mark_downloaded(c, files, function()
			finish(r)
		end)
	end, meta)
end

local function upload_cmds(h, pairs_: { { string } }): { string }
	local cmds = { "set cmd:fail-exit no" }
	local dirs = {}
	for _, p in pairs_ do
		local d = dirname(p[2])
		if not dirs[d] and d ~= "." and d ~= "~" and d ~= "/" then
			dirs[d] = true
			table.insert(cmds, "mkdir -p -f " .. qp(d))
		end
	end
	table.insert(cmds, "set cmd:fail-exit yes")
	for _, p in pairs_ do
		table.insert(cmds, "echo " .. q("Transferring file `" .. basename(p[2]) .. "'"))
		put_cmds(cmds, p[1], p[2])
	end
	return cmds
end

local function upload(st, es)
	local c = st.conn
	local h = c.h
	local pairs_, mirrors, missing = {}, {}, {}
	for _, e in es do
		local remote = join(c.cwd, e.name)
		local src = local_for(h, remote)
		if not src then
			local s = scratch_for(h, remote)
			if c.scratch[s] then
				src = s
			end
		end
		if not src or not tern.fs.exists(src) then
			table.insert(missing, e.name)
		elseif e.kind == "dir" then
			table.insert(mirrors, "mirror -R --verbose=1 " .. exclude_args(h) .. " " .. q(src) .. " " .. qp(remote))
		else
			table.insert(pairs_, { src, remote })
		end
	end
	if #missing > 0 then
		local what = if #missing == 1 then missing[1] else #missing .. " items"
		status(st, "No local copy of " .. what .. (if local_root(h) then "" else ". Set a local folder for this host"), "warning")
		return
	end
	local cmds = if #pairs_ > 0 then upload_cmds(h, pairs_) else {}
	for _, m in mirrors do
		table.insert(cmds, m)
	end
	guard_then(st, h, pairs_, function()
		job(st, batch_label("Uploading", es), cmds, XFER_TIMEOUT, function(r)
			known_put(h, parse_stat(r.out))
			list(st, c.cwd)
		end, {})
	end)
end

-- Files picked on the Mac go into the folder you're in.
local function upload_new(st, paths: { string })
	local c = st.conn
	if not c then
		return
	end
	local h = c.h
	local existing = {}
	for _, e in c.entries do
		existing[e.name] = true
	end
	local pairs_, mirrors, names, clash = {}, {}, {}, {}
	for _, p in paths do
		p = string.gsub(p, "/+$", "")
		if p ~= "" and tern.fs.exists(p) then
			local name = basename(p)
			local remote = join(c.cwd, name)
			if pcall(tern.fs.list, p) then
				table.insert(mirrors, "mirror -R --verbose=1 " .. exclude_args(h) .. " " .. q(p) .. " " .. qp(remote))
			else
				table.insert(pairs_, { p, remote })
			end
			table.insert(names, name)
			if existing[name] then
				table.insert(clash, name)
			end
		end
	end
	if #names == 0 then
		status(st, "Nothing to upload", "warning")
		return
	end
	local cmds = if #pairs_ > 0 then upload_cmds(h, pairs_) else {}
	for _, m in mirrors do
		table.insert(cmds, m)
	end
	local label = if #names == 1 then "Uploading " .. names[1] else "Uploading " .. #names .. " items"
	local function go()
		job(st, label, cmds, XFER_TIMEOUT, function(r)
			known_put(h, parse_stat(r.out))
			list(st, c.cwd)
		end, {})
	end
	if #clash > 0 then
		local what = if #clash == 1 then clash[1] else #clash .. " items"
		ask(st, what .. " already exists in " .. c.cwd .. ". Replace it?", "Replace", go, function()
			status(st, "Upload cancelled", nil)
		end)
	else
		go()
	end
end

local CHOOSE_FILES = {
	"on run argv",
	'set picked to choose file with prompt "Upload to the server" with multiple selections allowed',
	'set out to ""',
	"repeat with f in picked",
	"set out to out & POSIX path of f & linefeed",
	"end repeat",
	"return out",
	"end run",
}

local function pick_upload(st)
	local c = st.conn
	if not c or c.picking then
		return
	end
	local argv = { "/usr/bin/osascript" }
	for _, line in CHOOSE_FILES do
		table.insert(argv, "-e")
		table.insert(argv, line)
	end
	c.picking = true
	tern.process.run(argv, { timeout_ms = 10 * 60 * 1000 }, function(r)
		c.picking = false
		if st.conn ~= c or not alive(st) then
			return
		end
		if r.status == 0 then
			local paths = {}
			for line in string.gmatch(r.stdout or "", "[^\r\n]+") do
				table.insert(paths, line)
			end
			upload_new(st, paths)
		end
		st.cx:render()
	end)
end

local function rename(st, from: string, to: string)
	local c = st.conn
	to = trim(to)
	if to == "" or to == from or string.find(to, "/", 1, true) then
		if string.find(to, "/", 1, true) then
			status(st, "A name can't contain /", "warning")
		end
		return
	end
	job(st, "Renaming " .. from, { "mv " .. qp(join(c.cwd, from)) .. " " .. qp(join(c.cwd, to)) }, LIST_TIMEOUT, function()
		list(st, c.cwd)
	end)
end

local function make_dir(st, name: string)
	local c = st.conn
	name = trim(name)
	if name == "" then
		return
	end
	if string.find(name, "/", 1, true) then
		status(st, "A name can't contain /", "warning")
		return
	end
	job(st, "Creating " .. name, { "mkdir " .. qp(join(c.cwd, name)) }, LIST_TIMEOUT, function()
		list(st, c.cwd)
	end)
end

-- Fetches the server's copy beside the local one and opens a unified diff.
local function compare_local(st, e)
	local c = st.conn
	local h = c.h
	if e.kind ~= "file" then
		status(st, "Compare works on files", "warning")
		return
	end
	local remote = join(c.cwd, e.name)
	local src = local_for(h, remote)
	if not src then
		local sc = scratch_for(h, remote)
		if c.scratch[sc] then
			src = sc
		end
	end
	if not src or not tern.fs.exists(src) then
		status(st, "No local copy of " .. e.name, "warning")
		return
	end
	local dir = tern.plugin.data .. "/compare/" .. h.id
	pcall(tern.fs.mkdir, dir)
	local tmp = dir .. "/" .. e.name
	job(st, "Comparing " .. e.name, { "get " .. qp(remote) .. " -o " .. q(tmp) }, XFER_TIMEOUT, function(r)
		if not r.ok then
			return
		end
		tern.process.run({ "/usr/bin/diff", "-u", "--label", "local: " .. src, "--label", "remote: " .. remote, src, tmp }, { timeout_ms = 20000 }, function(d)
			if not alive(st) then
				return
			end
			if d.status == 0 then
				status(st, e.name .. ": same as your local copy", "success")
			elseif d.status == 1 then
				local out = dir .. "/" .. e.name .. ".diff"
				local ok = pcall(tern.fs.write, out, d.stdout)
				if ok then
					st.cx:open(out)
					status(st, "Compared " .. e.name .. " (local → remote)", nil)
				else
					status(st, "Couldn't write the diff", "error")
				end
			else
				status(st, "Compare failed: " .. (string.match(d.stderr or "", "[^\n]+") or "diff error"), "error")
			end
			st.cx:render()
		end)
	end)
end

-- An empty file in the folder you're in, opened for editing.
local function make_file(st, name: string)
	local c = st.conn
	name = trim(name)
	if name == "" then
		return
	end
	if string.find(name, "/", 1, true) then
		status(st, "A name can't contain /", "warning")
		return
	end
	for _, e in c.entries do
		if e.name == name then
			status(st, name .. " already exists", "warning")
			return
		end
	end
	local empty = tern.plugin.data .. "/empty"
	pcall(tern.fs.mkdir, tern.plugin.data)
	pcall(tern.fs.write, empty, "")
	local cmds = { "set cmd:fail-exit yes" }
	put_cmds(cmds, empty, join(c.cwd, name))
	job(st, "Creating " .. name, cmds, LIST_TIMEOUT, function(r)
		known_put(c.h, parse_stat(r.out))
		if r.ok then
			download(st, { { name = name, kind = "file" } }, true)
		end
		list(st, c.cwd)
	end)
end

local function delete(st, es)
	local c = st.conn
	local cmds = {}
	for _, e in es do
		local remote = join(c.cwd, e.name)
		table.insert(cmds, if e.kind == "dir" then "rm -r " .. qp(remote) else "rm " .. qp(remote))
	end
	job(st, batch_label("Deleting", es), cmds, XFER_TIMEOUT, function()
		list(st, c.cwd)
	end)
end

local function sync(st, dir: string, dry: boolean)
	local c = st.conn
	local h = c.h
	local lr = local_root(h)
	if not lr then
		status(st, "Set a local folder for this host first (Edit host)", "warning")
		return
	end
	pcall(tern.fs.mkdir, lr)
	local flags = "--verbose=1 " .. (if dry then "--dry-run " else "") .. exclude_args(h)
	local cmd, label
	if dir == "down" then
		cmd = "mirror " .. flags .. " " .. qp(rroot(h)) .. " " .. q(lr)
		label = if dry then "Compare (remote → local)" else "Download all"
	else
		cmd = "mirror -R --only-newer " .. flags .. " " .. q(lr) .. " " .. qp(rroot(h))
		label = if dry then "Compare (local → remote)" else "Upload all"
	end
	log(st, "— " .. label .. " —")
	local guard = if dir == "down" and not dry then lr .. "/" else nil
	if guard then
		c.incoming[guard] = (c.incoming[guard] or 0) + 1
	end
	job(st, label, { cmd }, XFER_TIMEOUT, function(r)
		if guard then
			c.incoming[guard] = (c.incoming[guard] or 1) - 1
			if c.incoming[guard] <= 0 then
				c.incoming[guard] = nil
			end
			pcall(tern.fs.write, c.stamp, "")
		end
		if dry and r.ok then
			local n = 0
			for line in string.gmatch(r.out, "[^\r\n]+") do
				if string.find(line, "Transferring", 1, true) or string.find(line, "Making directory", 1, true) then
					n += 1
				end
			end
			status(st, string.format("%s: %d to transfer (see log)", label, n), if n > 0 then "warning" else "success")
			st.showlog = true
		elseif not dry and r.ok and dir == "up" then
			list(st, c.cwd)
		end
	end, if dry then nil else {})
end

---------------------------------------------------------------- upload on save

local function poll(st, c)
	if st.conn ~= c or not alive(st) then
		return
	end
	local h = c.h
	local again = function()
		tern.timer(POLL_MS, function()
			poll(st, c)
		end)
	end
	if not h.auto or c.pushing then
		again()
		return
	end
	local dirs = {}
	local lr = local_root(h)
	if lr then
		table.insert(dirs, lr)
	end
	if next(c.scratch) then
		table.insert(dirs, scratch_dir(h))
	end
	if #dirs == 0 then
		again()
		return
	end
	local script = [[
stamp="$1"; shift
[ -f "$stamp" ] || { touch "$stamp"; exit 0; }
touch "$stamp.new"
for d in "$@"; do
  [ -d "$d" ] && find "$d" -type f -newer "$stamp" ! -name ".in.*" ! -path "*/.git/*" ! -path "*/node_modules/*" -exec /usr/bin/stat -f "%Fm %z %N" {} + 2>/dev/null
done
mv "$stamp.new" "$stamp"
]]
	local argv = { "/bin/sh", "-c", script, "sh", c.stamp }
	for _, d in dirs do
		table.insert(argv, d)
	end
	tern.process.run(argv, { timeout_ms = 20000 }, function(r)
		if st.conn ~= c or not alive(st) then
			return
		end
		local todo = {}
		for sig, path in string.gmatch(r.stdout or "", "(%S+ %d+) ([^\r\n]+)") do
			if c.fetched[path] == sig then
				continue
			end
			local busy = false
			for p in c.incoming do
				if path == p or (string.sub(p, -1) == "/" and string.sub(path, 1, #p) == p) then
					busy = true
					break
				end
			end
			if busy then
				continue
			end
			local remote = c.scratch[path] or remote_for(h, path)
			if remote then
				local rel = under(path, lr or "") or basename(path)
				if not excluded(h, rel) then
					table.insert(todo, { path, remote })
				end
			end
		end
		if #todo == 0 then
			again()
			return
		end
		c.pushing = true
		local names = {}
		for _, p in todo do
			table.insert(names, basename(p[1]))
		end
		guard_then(st, h, todo, function()
			log(st, "Upload on save: " .. table.concat(names, ", "))
			job(st, "Uploading " .. table.concat(names, ", "), upload_cmds(h, todo), XFER_TIMEOUT, function(res)
				c.pushing = false
				known_put(h, parse_stat(res.out))
				if res.ok then
					st.cx:toast("info", "Uploaded", table.concat(names, ", "))
				else
					st.cx:toast("error", "Upload failed", res.message)
				end
			end)
		end, function()
			c.pushing = false
		end)
		again()
	end)
end

local function start_poll(st)
	local c = st.conn
	if not c or c.polling then
		return
	end
	c.polling = true
	pcall(tern.fs.mkdir, tern.plugin.data)
	pcall(tern.fs.remove, c.stamp)
	poll(st, c)
end

---------------------------------------------------------------- navigation

local function connect(st, h, cwd: string?)
	st.conn = {
		h = h,
		cwd = cwd or rroot(h),
		entries = {},
		sel = nil,
		loading = true,
		err = nil,
		fetched = {},
		incoming = {},
		scratch = {},
		pushing = false,
		polling = false,
		stamp = tern.plugin.data .. "/stamp-" .. h.id .. "-" .. tostring(st.cx.pane),
	}
	st.screen = "browse"
	st.log = {}
	list(st, st.conn.cwd)
	start_poll(st)
end

local function disconnect(st)
	st.conn = nil
	st.screen = "hosts"
	status(st, nil)
end

local function begin_edit(st, h)
	local vals = {}
	for _, f in FIELDS do
		local v = if h then h[f.id] else nil
		if f.id == "port" then
			v = if v then tostring(v) else ""
		elseif f.id == "exclude" and v == nil then
			v = DEFAULT_EXCLUDE
		end
		vals[f.id] = if f.id == "password" then "" else (v or "")
	end
	st.editRev = (st.editRev or 0) + 1
	st.edit = {
		rev = st.editRev,
		id = h and h.id,
		proto = (h and h.proto) or "sftp",
		vals = vals,
		picked = nil,
		pickRev = 0,
		pwTouched = false,
		hasPw = h ~= nil,
		test = nil,
		testing = false,
		auto = h ~= nil and h.auto == true,
		guard = h == nil or h.guard ~= false,
	}
	st.screen = "edit"
end

-- Takes the form's values from the UI, which owns them while you type.
local function apply_draft(st, draft)
	local e = st.edit
	if not e or type(draft) ~= "table" then
		return
	end
	for _, f in FIELDS do
		if f.id ~= "password" and draft[f.id] ~= nil then
			e.vals[f.id] = draft[f.id]
		end
	end
	if draft.proto == "sftp" or draft.proto == "ftp" or draft.proto == "ftps" then
		e.proto = draft.proto
	end
	if draft.auto == "1" or draft.auto == "0" then
		e.auto = draft.auto == "1"
	end
	if draft.guard == "1" or draft.guard == "0" then
		e.guard = draft.guard == "1"
	end
	if draft.pwTouched == "1" then
		e.pwTouched = true
		e.vals.password = draft.password or ""
	end
end

local function edited_host(st)
	local e = st.edit
	local v = e.vals
	return {
		id = e.id or "test",
		name = trim(v.name) ~= "" and trim(v.name) or trim(v.host),
		proto = e.proto,
		host = trim(v.host),
		port = tonumber(trim(v.port)),
		user = trim(v.user),
		remote = trim(v.remote),
		["local"] = trim(v["local"]),
		exclude = v.exclude,
		auto = e.auto == true,
		guard = e.guard ~= false,
	}
end

local function save_edit(st)
	local e = st.edit
	local h = edited_host(st)
	if h.host == "" then
		e.test = { tone = "error", text = "Host is required" }
		return
	end
	local hosts = load_hosts()
	local old, idx = nil, nil
	if e.id then
		old, idx = find_host(hosts, e.id)
	end
	if old then
		h.used = old.used
		hosts[idx] = h
	else
		h.id = new_id()
		table.insert(hosts, h)
	end
	save_hosts(hosts)
	if e.pwTouched then
		local pw = e.vals.password
		pwcache[h.id] = pw
		lftp.secret_set(h.id, h.name, pw, function(ok, err)
			if not ok then
				st.cx:toast("error", "Keychain", err or "Could not save the password")
			end
		end)
	end
	st.edit = nil
	st.screen = "hosts"
	st.hsel = h.id
	st.hosts = load_hosts()
	local c = st.conn
	if c and c.h.id == h.id then
		local was = c.h
		c.h = h
		st.screen = "browse"
		if h.auto and not was.auto then
			pcall(tern.fs.remove, c.stamp)
		end
		if was.proto ~= h.proto or was.host ~= h.host or was.port ~= h.port or was.user ~= h.user or e.pwTouched then
			list(st, c.cwd)
		end
	elseif c then
		st.screen = "browse"
	end
end

local function test_edit(st)
	local e = st.edit
	local h = edited_host(st)
	if h.host == "" then
		e.test = { tone = "error", text = "Host is required" }
		return
	end
	e.testing = true
	e.test = nil
	local function go(pw)
		run(st, h, pw, { "cd " .. qp(rroot(h)), "cls -1" }, LIST_TIMEOUT, function(r)
			if not alive(st) or st.edit ~= e then
				return
			end
			e.testing = false
			if r.ok then
				local n = 0
				for _ in string.gmatch(r.out, "[^\r\n]+") do
					n += 1
				end
				e.test = { tone = "success", text = string.format("Connected. %d items in %s", n, rroot(h)) }
			else
				e.test = { tone = "error", text = r.message }
			end
			st.cx:render()
		end)
	end
	if e.pwTouched or not e.id then
		go(e.vals.password)
	else
		with_pw({ id = e.id }, go)
	end
end

local function set_val(e, f: string, v: string)
	e.vals[f] = v
	e.pickRev += 1
	e.picked = { field = f, value = v, rev = e.pickRev }
end

local function pick_list(st, dir: string)
	local p = st.pick
	if not p then
		return
	end
	p.loading = true
	p.err = nil
	run(st, p.h, p.pw, { "cd " .. qp(dir), lftp.LIST }, LIST_TIMEOUT, function(r)
		if not alive(st) or st.pick ~= p then
			return
		end
		p.loading = false
		if r.ok then
			local dirs = {}
			for _, e in lftp.parse_list(r.out) do
				if e.kind ~= "file" then
					table.insert(dirs, e)
				end
			end
			p.cwd = dir
			p.dirs = dirs
			p.sel = nil
		else
			p.err = r.message
		end
		st.cx:render()
	end)
end

local function pick_remote(st)
	local e = st.edit
	local h = edited_host(st)
	if h.host == "" then
		e.test = { tone = "error", text = "Fill in the host first" }
		return
	end
	local start = rroot(h)
	st.pick = { h = h, pw = nil, cwd = start, dirs = {}, sel = nil, loading = true, err = nil }
	st.screen = "pick"
	local function go(pw)
		if not st.pick then
			return
		end
		st.pick.pw = pw
		pick_list(st, start)
	end
	if e.pwTouched or not e.id then
		go(e.vals.password)
	else
		with_pw({ id = e.id }, go)
	end
end

local function pick_done(st, choose: boolean)
	local p = st.pick
	st.pick = nil
	st.screen = "edit"
	if choose and p and st.edit then
		set_val(st.edit, "remote", if p.cwd == "~" then "" else p.cwd)
	end
end

local CHOOSE_FOLDER = {
	"on run argv",
	"set p to item 1 of argv",
	"try",
	"set d to (POSIX file p) as alias",
	'return POSIX path of (choose folder with prompt "Local folder for FTP Pane" default location d)',
	"on error number n",
	"if n is -128 then error number -128",
	"end try",
	'return POSIX path of (choose folder with prompt "Local folder for FTP Pane")',
	"end run",
}

local function pick_local(st)
	local e = st.edit
	local start = expand_local(e.vals["local"] or "")
	if start == "" or not tern.fs.exists(start) then
		start = home()
	end
	local argv = { "/usr/bin/osascript" }
	for _, line in CHOOSE_FOLDER do
		table.insert(argv, "-e")
		table.insert(argv, line)
	end
	table.insert(argv, start)
	e.pickingLocal = true
	local ok = pcall(function()
		tern.process.run(argv, { timeout_ms = 10 * 60 * 1000 }, function(r)
			e.pickingLocal = false
			if not alive(st) or st.edit ~= e then
				return
			end
			if r.status == 0 then
				local path = string.gsub(r.stdout, "%s+$", "")
				if #path > 1 then
					path = string.gsub(path, "/+$", "")
				end
				if path ~= "" then
					set_val(e, "local", short_local(path))
				end
			end
			st.cx:render()
		end)
	end)
	if not ok then
		e.pickingLocal = false
		e.test = { tone = "error", text = "Could not open the folder picker" }
	end
end

local function remove_host(st, id: string)
	local hosts = load_hosts()
	local _, idx = find_host(hosts, id)
	if idx then
		table.remove(hosts, idx)
		save_hosts(hosts)
		pwcache[id] = nil
		lftp.secret_set(id, "", "", function() end)
	end
	st.hosts = hosts
	st.hsel = nil
end

local function activate(st, name: string)
	local c = st.conn
	local e = entry(st, name)
	if not e then
		return
	end
	if e.kind == "dir" or e.kind == "link" then
		list(st, join(c.cwd, e.name))
	else
		download(st, { e }, true)
	end
end


---------------------------------------------------------------- model

local function edit_model(e)
	local vals = {}
	for _, f in FIELDS do
		if f.id ~= "password" then
			vals[f.id] = e.vals[f.id] or ""
		end
	end
	return {
		rev = e.rev,
		id = e.id,
		isNew = e.id == nil,
		proto = e.proto,
		vals = vals,
		hasPw = e.hasPw and not e.pwTouched,
		test = e.test,
		testing = e.testing == true,
		pickingLocal = e.pickingLocal == true,
		picked = e.picked,
		auto = e.auto == true,
		guard = e.guard ~= false,
	}
end

local ASKPASS = tern.plugin.data .. "/askpass.sh"
local ASKPASS_SCRIPT = [[#!/bin/sh
ask() {
  printf '%s' "$1" > /dev/tty
  [ "$2" = secret ] && stty -echo < /dev/tty
  IFS= read -r a < /dev/tty
  [ "$2" = secret ] && { stty echo < /dev/tty; printf '
' > /dev/tty; }
  printf '%s
' "$a"
}
case "$1" in
  *assword:*)
    if [ -n "$FTP_PANE_MARK" ] && [ ! -e "$FTP_PANE_MARK" ]; then
      : > "$FTP_PANE_MARK"
      line=$(/usr/bin/security find-generic-password -s tern-ftp-pane -a "$FTP_PANE_HOST" -g 2>&1 >/dev/null | grep '^password: ')
      case "$line" in
        'password: 0x'*) hex=${line#password: 0x}; printf '%s' "${hex%% *}" | /usr/bin/xxd -r -p; echo; exit 0 ;;
        'password: "'*) pw=${line#password: \"}; printf '%s\n' "${pw%\"}"; exit 0 ;;
      esac
    fi
    ask "$1" secret
    ;;
  *) ask "$1" ;;
esac
]]

local function sq(s: string): string
	return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

-- A shell line that logs in over ssh and lands in `cwd`.
local function ssh_command(h, cwd: string): string?
	if h.proto ~= "sftp" then
		return nil
	end
	local dir
	if cwd == "~" then
		dir = "~"
	elseif string.sub(cwd, 1, 2) == "~/" then
		dir = "~/" .. sq(string.sub(cwd, 3))
	else
		dir = sq(cwd)
	end
	local remote = "cd " .. dir .. " && exec \"$SHELL\" -l"
	local target = if h.user and h.user ~= "" then h.user .. "@" .. h.host else h.host
	local known = "UserKnownHostsFile=~/.ssh/known_hosts \"" .. lftp.known_hosts .. "\""
	local ssh = "ssh -t -o " .. sq(known) .. " -p " .. tostring(h.port or 22) .. " " .. sq(target) .. " " .. sq(remote)
	return 'm="$(mktemp -u /tmp/ftp-pane.XXXXXX)"; SSH_ASKPASS=' .. sq(ASKPASS) .. " SSH_ASKPASS_REQUIRE=force FTP_PANE_HOST=" .. sq(h.id) .. ' FTP_PANE_MARK="$m" ' .. ssh .. '; rm -f "$m"'
end

-- Writes the askpass helper: the first password prompt gets the Keychain
-- password; anything else (a retry, a host key question) asks in the terminal.
local function write_askpass(cb: (boolean) -> ())
	local ok = pcall(function()
		pcall(tern.fs.mkdir, tern.plugin.data)
		tern.fs.write(ASKPASS, ASKPASS_SCRIPT)
	end)
	if not ok then
		cb(false)
		return
	end
	tern.process.run({ "/bin/chmod", "700", ASKPASS }, { timeout_ms = 5000 }, function(r)
		cb(r.status == 0)
	end)
end

local function model(st)
	local m = {
		pane = st.cx.pane,
		screen = st.screen,
		jobs = st.jobs,
		xfers = tern.json.array({}),
		msg = st.msg,
		tone = st.tone,
		hosts = tern.json.array({}),
		log = table.concat(st.log, "\n"),
		fields = FIELDS,
		sorts = tern.kv.get("sorts") or {},
		complete = st.complete,
		ask = if st.ask then { rev = st.ask.rev, title = st.ask.title, message = st.ask.message, confirm = st.ask.confirm } else nil,
	}
	local ids = {}
	for id in st.xfers do
		table.insert(ids, id)
	end
	table.sort(ids, function(a, b)
		return tonumber(a) < tonumber(b)
	end)
	for _, id in ids do
		table.insert(m.xfers, { id = id, text = xfer_text(st.xfers[id]) })
	end
	for _, h in st.hosts do
		table.insert(m.hosts, {
			id = h.id,
			name = h.name or h.host,
			addr = addr(h),
			map = short_local(local_root(h)),
			used = h.used or 0,
			usedText = ago(h.used),
		})
	end
	if st.screen == "edit" and st.edit then
		m.edit = edit_model(st.edit)
	elseif st.screen == "pick" and st.pick then
		local p = st.pick
		local dirs = tern.json.array({})
		for _, d in p.dirs do
			table.insert(dirs, { name = d.name, kind = d.kind })
		end
		m.pick = { host = p.h.host, cwd = p.cwd, dirs = dirs, loading = p.loading == true, err = p.err }
	elseif st.screen == "browse" and st.conn then
		local c = st.conn
		local entries = tern.json.array({})
		for _, e in c.entries do
			table.insert(entries, {
				name = e.name,
				kind = e.kind,
				size = if e.kind == "dir" then "" else human(e.size),
				mtime = when(e.mtime),
				bytes = if e.kind == "dir" then -1 else (e.size or 0),
				ts = e.mtime or 0,
			})
		end
		local mapped = local_root(c.h)
		m.conn = {
			id = c.h.id,
			ssh = c.h.proto == "sftp",
			name = c.h.name or c.h.host,
			cwd = c.cwd,
			root = rroot(c.h),
			mapped = if mapped then short_local(mapped) else nil,
			auto = c.h.auto == true,
			loading = c.loading == true,
			err = c.err,
			entries = entries,
			busyDown = st.active["Download all"] ~= nil,
			busyUp = st.active["Upload all"] ~= nil,
			busyCompare = st.active["Compare (remote → local)"] ~= nil or st.active["Compare (local → remote)"] ~= nil,
		}
	end
	return m
end

---------------------------------------------------------------- events

-- The UI sends drafts as "key\tvalue" lines.
local function decode_draft(text: string?)
	local d = {}
	for line in string.gmatch(text or "", "[^\n]+") do
		local k, v = string.match(line, "^([^\t]*)\t(.*)$")
		if k then
			d[k] = v
		end
	end
	return d
end

local function mark_used(st, h)
	local hosts = load_hosts()
	local saved = find_host(hosts, h.id)
	if saved then
		saved.used = os.time()
		h.used = saved.used
		save_hosts(hosts)
		st.hosts = hosts
	end
end

-- ⌃Space in an address bar: the subfolders of `base` (as typed, up to its
-- last "/"); the window filters them as the rest is typed.
local function complete(st, scope: string, base: string)
	local h, cwd, pw
	if scope == "pick" and st.pick then
		h, cwd, pw = st.pick.h, st.pick.cwd, st.pick.pw
	elseif scope == "browse" and st.conn then
		h, cwd = st.conn.h, st.conn.cwd
	else
		return
	end
	local dir = if base == "" then cwd else resolve(cwd, base)
	st.compRev = (st.compRev or 0) + 1
	local rev = st.compRev
	local function go(pw_: string?)
		run(st, h, pw_, { "cd " .. qp(dir), lftp.LIST }, LIST_TIMEOUT, function(r)
			if not alive(st) or st.compRev ~= rev then
				return
			end
			local items = tern.json.array({})
			if r.ok then
				for _, e in lftp.parse_list(r.out) do
					if e.kind ~= "file" then
						table.insert(items, { name = e.name, kind = e.kind })
					end
				end
				table.sort(items, function(x, y)
					return string.lower(x.name) < string.lower(y.name)
				end)
			end
			st.complete = { scope = scope, rev = rev, base = base, items = items, err = if r.ok then nil else r.message }
			st.cx:render()
		end)
	end
	if pw ~= nil then
		go(pw)
	else
		with_pw(h, go)
	end
end

local function on_host(st, act: string, id: string?)
	local h = if id then find_host(st.hosts, id) else nil
	if act == "add" then
		begin_edit(st, nil)
	elseif act == "connect" and h then
		mark_used(st, h)
		connect(st, h)
	elseif act == "edit" and h then
		begin_edit(st, h)
	elseif act == "duplicate" and h then
		begin_edit(st, h)
		st.edit.id = nil
		st.edit.hasPw = false
		st.edit.vals.name = (h.name or h.host) .. " copy"
	elseif act == "delete" and id then
		for hid in string.gmatch(id, "[^\n]+") do
			remove_host(st, hid)
		end
	end
end

local function on_edit(st, act: string, value: string?)
	if act == "cancel" then
		st.edit = nil
		st.screen = if st.conn then "browse" else "hosts"
		return
	end
	apply_draft(st, decode_draft(value))
	if act == "save" then
		save_edit(st)
	elseif act == "test" then
		test_edit(st)
	elseif act == "pickremote" then
		pick_remote(st)
	elseif act == "picklocal" then
		pick_local(st)
	end
end

local function on_pick(st, act: string, value: string?)
	local p = st.pick
	if not p then
		return
	end
	if act == "open" and value then
		pick_list(st, join(p.cwd, value))
	elseif act == "go" and value then
		pick_list(st, resolve(p.cwd, value))
	elseif act == "complete" then
		complete(st, "pick", value or "")
	elseif act == "up" then
		pick_list(st, parent(p.cwd))
	elseif act == "home" then
		pick_list(st, "~")
	elseif act == "rootdir" then
		pick_list(st, "/")
	elseif act == "choose" then
		pick_done(st, true)
	elseif act == "cancel" then
		pick_done(st, false)
	end
end

local function on_browse(st, act: string, value: string?)
	local c = st.conn
	if not c then
		return
	end
	if act == "hosts" then
		disconnect(st)
	elseif act == "stop" and value then
		stop_xfer(st, value)
	elseif act == "ssh" then
		local cmd = ssh_command(c.h, c.cwd)
		if cmd then
			write_askpass(function(ok)
				if not ok then
					status(st, "Couldn't write the SSH password helper", "error")
					st.cx:render()
					return
				end
				local enc = string.gsub(cmd, "[^%w%-%._~]", function(ch)
					return string.format("%%%02X", string.byte(ch))
				end)
				st.cx:open("tern-ftp-pane:ssh?" .. enc)
			end)
		end
	elseif act == "copycwd" then
		st.cx:copy(c.cwd)
		status(st, "Copied " .. c.cwd, nil)
	elseif act == "go" and value then
		list(st, resolve(c.cwd, value))
	elseif act == "complete" then
		complete(st, "browse", value or "")
	elseif act == "up" then
		list(st, parent(c.cwd))
	elseif act == "refresh" then
		list(st, c.cwd)
	elseif act == "root" then
		list(st, rroot(c.h))
	elseif act == "sync" then
		sync(st, if value == "down" then "down" else "up", false)
	elseif act == "compare" then
		sync(st, "down", true)
		sync(st, "up", true)
	elseif act == "uploadpick" then
		pick_upload(st)
	elseif act == "mkdir" and value then
		make_dir(st, value)
	elseif act == "mkfile" and value then
		make_file(st, value)
	elseif act == "rename" and value then
		local from, to = string.match(value, "^([^\t]+)\t(.*)$")
		if from then
			rename(st, from, to)
		end
	elseif value then
		local es = {}
		for name in string.gmatch(value, "[^\n]+") do
			local e = entry(st, name)
			if e then
				table.insert(es, e)
			end
		end
		if #es == 0 then
			return
		end
		if act == "open" then
			activate(st, es[1].name)
		elseif act == "download" then
			download(st, es, false)
		elseif act == "upload" then
			upload(st, es)
		elseif act == "difflocal" then
			compare_local(st, es[1])
		elseif act == "openlocal" then
			local e = es[1]
			local remote = join(c.cwd, e.name)
			local path = local_for(c.h, remote)
			if not path then
				local sp = scratch_for(c.h, remote)
				if c.scratch[sp] then
					path = sp
				end
			end
			if path and e.kind ~= "dir" and tern.fs.exists(path) then
				st.cx:open(path)
			else
				status(st, "No local copy of " .. e.name .. ". Download it first", "warning")
			end
		elseif act == "copypath" then
			local paths = {}
			for _, e in es do
				table.insert(paths, join(c.cwd, e.name))
			end
			st.cx:copy(table.concat(paths, "\n"))
			status(st, if #paths == 1 then "Copied " .. paths[1] else "Copied " .. #paths .. " paths", nil)
		elseif act == "delete" then
			delete(st, es)
		end
	end
end

local function on_event(st, ev)
	local scope, act, value = ev.key, ev.ev, ev.value
	if scope == "hosts" then
		on_host(st, act, value)
	elseif scope == "edit" and st.edit then
		on_edit(st, act, value)
	elseif scope == "pick" then
		on_pick(st, act, value)
	elseif scope == "browse" then
		on_browse(st, act, value)
	elseif scope == "ask" then
		local a = st.ask
		if a and tostring(a.rev) == value then
			st.ask = nil
			if act == "confirm" then
				a.run()
			elseif a.cancel then
				a.cancel()
			end
		end
	elseif scope == "ui" and act == "sort" and value then
		local tbl, col, dir = string.match(value, "^(%w+):(%w+):(%w+)$")
		if tbl then
			local sorts = tern.kv.get("sorts") or {}
			sorts[tbl] = { col = col, dir = dir }
			tern.kv.set("sorts", sorts)
		end
	end
end

---------------------------------------------------------------- block

tern.block.define("panel", {
	init = function(cx, _args, saved)
		local st = {
			cx = cx,
			screen = "hosts",
			hosts = load_hosts(),
			edit = nil,
			pick = nil,
			conn = nil,
			log = {},
			jobs = 0,
			active = {},
			xfers = {},
			msg = nil,
			tone = nil,
			stopped = false,
		}
		if saved and saved.host then
			local h = find_host(st.hosts, saved.host)
			if h then
				connect(st, h, saved.cwd)
			end
		end
		return st
	end,
	title = function(st)
		if st.conn then
			return "FTP · " .. (st.conn.h.name or st.conn.h.host)
		end
		return "FTP"
	end,
	model = function(st, _cx)
		return model(st)
	end,
	event = function(st, ev, _cx)
		on_event(st, ev)
	end,
	unmount = function(st, _cx)
		st.stopped = true
	end,
	save = function(st)
		if st.conn then
			return { host = st.conn.h.id, cwd = st.conn.cwd }
		end
		return { host = tern.json.null }
	end,
})
