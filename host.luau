local ui = tern.ui
local lftp = require("./lib/lftp")
local tf = require("./lib/textfield")

local q, qp = lftp.q, lftp.qp

local LIST_TIMEOUT = 45000
local XFER_TIMEOUT = 30 * 60 * 1000
local POLL_MS = 2000
local SKIP_MS = 4000
local DEFAULT_EXCLUDE = ".git/, .idea/, .vscode/, node_modules/, .DS_Store"

local FIELDS = {
	{ id = "name", label = "Name", hint = "Shown in the host list" },
	{ id = "host", label = "Host", mono = true },
	{ id = "port", label = "Port", hint = "Blank: 22 for SFTP, 21 for FTP and FTPS", mono = true },
	{ id = "user", label = "Username", mono = true },
	{ id = "password", label = "Password", secret = true },
	{ id = "remote", label = "Remote folder", hint = "Blank: the login folder", mono = true },
	{ id = "local", label = "Local folder", hint = "Mapped to the remote folder for sync and upload on save", mono = true },
	{ id = "exclude", label = "Exclude", hint = "Comma-separated globs that sync and upload on save skip", mono = true },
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
		table.insert(st.log, l)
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

-- Runs lftp commands for the connected host, tracking a busy label.
local function job(st, label: string, cmds: { string }, timeout: number, done: ((any) -> ())?)
	local c = st.conn
	if not c then
		return
	end
	local h = c.h
	st.jobs += 1
	st.active[label] = (st.active[label] or 0) + 1
	status(st, label .. "…", "pending")
	st.cx:render()
	with_pw(h, function(pw)
		lftp.run(h, pw, cmds, timeout, function(r)
			st.jobs -= 1
			st.active[label] = (st.active[label] or 1) - 1
			if st.active[label] <= 0 then
				st.active[label] = nil
			end
			if not alive(st) then
				return
			end
			if r.out ~= "" and label ~= "Listing" then
				log(st, r.out)
			end
			if not r.ok then
				log(st, r.err)
				status(st, label .. " failed: " .. r.message, "error")
			else
				status(st, label .. ": done", "success")
			end
			if done then
				done(r)
			end
			st.cx:render()
		end)
	end)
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
			status(st, string.format("%d items in %s", #c.entries, dir), nil)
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

local function mark_downloaded(st, path: string)
	st.conn.skip[path] = tern.now()
end

local function download(st, e, open_after: boolean)
	local c = st.conn
	local h = c.h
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
		job(st, "Downloading " .. e.name, { "mirror --verbose=1 " .. exclude_args(h) .. " " .. qp(remote) .. " " .. q(dest) }, XFER_TIMEOUT)
		return
	end
	pcall(tern.fs.mkdir, dirname(dest))
	job(st, (if open_after then "Opening " else "Downloading ") .. e.name, { "get " .. qp(remote) .. " -o " .. q(dest) }, XFER_TIMEOUT, function(r)
		if r.ok then
			mark_downloaded(st, dest)
			if under(dest, scratch_dir(h)) then
				c.scratch[dest] = remote
			end
			if open_after then
				st.cx:open(dest)
				if not h.auto then
					status(st, "Opened " .. e.name .. ". Turn on Upload on save to send edits back", nil)
				end
			end
		end
	end)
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
		table.insert(cmds, "put " .. q(p[1]) .. " -o " .. qp(p[2]))
	end
	return cmds
end

local function upload(st, e)
	local c = st.conn
	local h = c.h
	local remote = join(c.cwd, e.name)
	local src = local_for(h, remote)
	if not src then
		local s = scratch_for(h, remote)
		if c.scratch[s] then
			src = s
		end
	end
	if not src or not tern.fs.exists(src) then
		status(st, "No local copy of " .. e.name .. (if local_root(h) then "" else ". Set a local folder for this host"), "warning")
		return
	end
	if e.kind == "dir" then
		job(st, "Uploading " .. e.name, { "mirror -R --verbose=1 " .. exclude_args(h) .. " " .. q(src) .. " " .. qp(remote) }, XFER_TIMEOUT, function()
			list(st, c.cwd)
		end)
	else
		job(st, "Uploading " .. e.name, upload_cmds(h, { { src, remote } }), XFER_TIMEOUT, function()
			list(st, c.cwd)
		end)
	end
end

local function delete(st, e)
	local c = st.conn
	local remote = join(c.cwd, e.name)
	local cmd = if e.kind == "dir" then "rm -r " .. qp(remote) else "rm " .. qp(remote)
	job(st, "Deleting " .. e.name, { cmd }, XFER_TIMEOUT, function()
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
	job(st, label, { cmd }, XFER_TIMEOUT, function(r)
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
	end)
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
  [ -d "$d" ] && find "$d" -type f -newer "$stamp" ! -path "*/.git/*" ! -path "*/node_modules/*" 2>/dev/null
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
		local now = tern.now()
		local todo = {}
		for path in string.gmatch(r.stdout or "", "[^\r\n]+") do
			local t = c.skip[path]
			if t and now - t < SKIP_MS then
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
		log(st, "Upload on save: " .. table.concat(names, ", "))
		job(st, "Uploading " .. table.concat(names, ", "), upload_cmds(h, todo), XFER_TIMEOUT, function(res)
			c.pushing = false
			if res.ok then
				st.cx:toast("info", "Uploaded", table.concat(names, ", "))
			else
				st.cx:toast("error", "Upload failed", res.message)
			end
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
		skip = {},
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
	st.confirm = nil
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
	local cur = {}
	for k, v in vals do
		cur[k] = #v
	end
	st.edit = {
		id = h and h.id,
		proto = (h and h.proto) or "sftp",
		vals = vals,
		cur = cur,
		focus = "name",
		pwTouched = false,
		hasPw = h ~= nil,
		test = nil,
		testing = false,
	}
	st.screen = "edit"
	st.cx:frame({ { "focus", "main.form.f_name.v" } })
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
		h.auto = old.auto
		hosts[idx] = h
	else
		h.id = new_id()
		h.auto = false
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
		lftp.run(h, pw, { "cd " .. qp(rroot(h)), "cls -1" }, LIST_TIMEOUT, function(r)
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
	e.cur[f] = #v
	e.focus = f
end

local function refocus(st)
	if st.edit then
		st.cx:frame({ { "focus", "main.form.f_" .. st.edit.focus .. ".v" } })
	end
end

local function pick_list(st, dir: string)
	local p = st.pick
	if not p then
		return
	end
	p.loading = true
	p.err = nil
	lftp.run(p.h, p.pw, { "cd " .. qp(dir), lftp.LIST }, LIST_TIMEOUT, function(r)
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
	refocus(st)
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
			refocus(st)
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

local function set_auto(st, on: boolean)
	local c = st.conn
	if not c then
		return
	end
	c.h.auto = on
	local hosts = load_hosts()
	local h = find_host(hosts, c.h.id)
	if h then
		h.auto = on
		save_hosts(hosts)
	end
	if on then
		pcall(tern.fs.remove, c.stamp)
		local where = local_root(c.h)
		status(st, if where then "Upload on save: watching " .. short_local(where) else "Upload on save: watching files opened from here", "success")
	else
		status(st, "Upload on save off", nil)
	end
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
		download(st, e, true)
	end
end

local function ask(st, title: string, text: string, act: string, value: string)
	st.confirm = { title = title, text = text, act = act, value = value }
end

---------------------------------------------------------------- views

local function btn(text: string, act: string, props: { [string]: any }?)
	local p = props or {}
	p.actions = { click = act }
	return ui.button(text, p)
end

local function keyed(node, key: string)
	local p = node.p or {}
	p.key = key
	node.p = p
	return node
end

local function spinner(text: string)
	return ui.node("spinner", { style = "dots", label = { ui.span(text, "muted") } })
end

local function status_line(st)
	if not st.msg then
		return ui.text({ ui.span(" ", "muted") })
	end
	local s = if st.tone == "error" then "error" elseif st.tone == "warning" then "warning" elseif st.tone == "success" then "success" else "muted"
	return ui.text({ ui.span(st.msg, s) })
end

local function hosts_view(st)
	local rows = {}
	for _, h in st.hosts do
		table.insert(rows, {
			id = h.id,
			cells = {
				name = { text = h.name or h.host, icon = "server" },
				addr = { ui.span(addr(h), "mono") },
				map = { ui.span(short_local(local_root(h)), "muted") },
			},
			menu = { "connect", "edit", "duplicate", "delete" },
		})
	end
	return {
		main = ui.col({
			keyed(ui.row({
				ui.text({ ui.span("FTP hosts", "title") }),
				btn("Add host", "add", { variant = "primary", icon = "plus", size = "sm" }),
			}), "head"),
			ui.node("table", {
				key = "hosts",
				cols = {
					{ id = "name", head = "Name", grow = 1, priority = 3 },
					{ id = "addr", head = "Address", priority = 2, truncate = "middle" },
					{ id = "map", head = "Local folder", priority = 1, truncate = "start" },
				},
				rows = rows,
				selectable = true,
				selected = st.hsel,
				empty = "No hosts yet. Add one to start.",
			}),
			ui.text({ ui.span("Double-click or Enter to connect · e to edit · right-click for more", "muted") }),
		}),
		dock = ui.col({ status_line(st) }),
	}
end

local function edit_view(st)
	local e = st.edit
	local fields = {}
	for _, f in FIELDS do
		local v = e.vals[f.id]
		local hint = f.hint
		local placeholder = nil
		if f.id == "password" then
			if e.hasPw and not e.pwTouched then
				placeholder = "Saved in Keychain · type to replace"
			end
			hint = "Kept in the macOS Keychain. Blank with SFTP: use your SSH key"
		end
		table.insert(fields, ui.node("field", { key = "f_" .. f.id, label = f.label, hint = hint }, {
			ui.node("input", {
				key = "v",
				text = v,
				cursor = tf.u16(string.sub(v, 1, e.cur[f.id])),
				secret = f.secret or nil,
				mono = f.mono or nil,
				placeholder = placeholder,
				buttons = if f.id == "remote"
					then { { act = "pickremote", icon = "folder", text = "Browse", title = "Browse remote folders" } }
					elseif f.id == "local" then { { act = "picklocal", icon = "folder", text = "Choose", title = "Choose a local folder", busy = e.pickingLocal or nil } }
					else nil,
			}),
		}))
	end
	local protos = {}
	for _, p in { { "sftp", "SFTP" }, { "ftp", "FTP" }, { "ftps", "FTPS" } } do
		table.insert(protos, btn(p[2], "proto=" .. p[1], { on = e.proto == p[1], size = "sm" }))
	end
	local result = if e.testing
		then spinner("Testing connection…")
		elseif e.test then ui.text({ ui.span(e.test.text, e.test.tone) })
		else ui.text({ ui.span(" ", "muted") })
	return {
		main = ui.col({
			keyed(ui.text({ ui.span(if e.id then "Edit host" else "New host", "title") }), "title"),
			keyed(ui.row(protos), "protos"),
			ui.node("col", { key = "form" }, fields),
			keyed(result, "result"),
		}),
		dock = ui.col({
			ui.row({
				btn("Save", "save", { variant = "primary", keys = { "enter" } }),
				btn("Test connection", "test", { busy = e.testing or nil }),
				btn("Cancel", "cancel", { variant = "quiet", keys = { "escape" } }),
			}),
		}),
	}
end

local function pick_view(st)
	local p = st.pick
	local rows = {}
	for _, e in p.dirs do
		table.insert(rows, {
			id = e.name,
			cells = { name = { text = e.name, icon = if e.kind == "link" then "link" else "folder", tone = "accent" } },
		})
	end
	local main = {
		keyed(ui.text({ ui.span("Choose remote folder", "title") }), "title"),
		keyed(ui.text({ ui.span(p.h.host, "strong"), ui.span("  "), ui.span(p.cwd, "code") }), "path"),
		keyed(ui.row({
			btn("Up", "up", { icon = "arrow-up", size = "sm", keys = { "backspace" } }),
			btn("Login folder", "home", { size = "sm", variant = "quiet" }),
			btn("/", "rootdir", { size = "sm", variant = "quiet" }),
		}), "nav"),
	}
	if p.err then
		table.insert(main, keyed(ui.card({ ui.span("Error", "error") }, { ui.text({ ui.span(p.err) }) }, { tone = "error" }), "err"))
	end
	if p.loading then
		table.insert(main, keyed(spinner("Loading " .. p.cwd .. "…"), "spin"))
	end
	table.insert(main, ui.node("table", {
		key = "dirs",
		cols = { { id = "name", head = "Folder", grow = 1 } },
		rows = rows,
		selectable = true,
		selected = p.sel,
		empty = if p.loading then "" else "No subfolders",
	}))
	table.insert(main, ui.text({ ui.span("Double-click or Enter to open a folder", "muted") }))
	return {
		main = ui.col(main),
		dock = ui.col({
			ui.row({
				btn("Use this folder", "choose", { variant = "primary", busy = p.loading or nil, disabled = (not p.loading and p.err ~= nil) and "This folder could not be opened" or nil }),
				btn("Cancel", "cancel", { variant = "quiet", keys = { "escape" } }),
			}),
			ui.text({ ui.span(if p.cwd == "~" then "Saves as blank: the login folder" else "Saves as " .. p.cwd, "muted") }),
		}),
	}
end

local function crumbs(c)
	return ui.text({ ui.span(c.h.name or c.h.host, "strong"), ui.span("  "), ui.span(c.cwd, "code") })
end

local function browse_view(st)
	local c = st.conn
	local h = c.h
	local rows = {}
	for _, e in c.entries do
		local icon = if e.kind == "dir" then "folder" elseif e.kind == "link" then "link" else "file"
		table.insert(rows, {
			id = e.name,
			cells = {
				name = { text = e.name, icon = icon, tone = if e.kind == "dir" then "accent" else nil },
				size = if e.kind == "dir" then "" else human(e.size),
				mtime = when(e.mtime),
			},
			menu = { "open", "download", "upload", "copy-path", "delete" },
		})
	end
	local mapped = local_root(h)
	local main = {
		keyed(ui.row({
			btn("", "hosts", { icon = "arrow-left", variant = "quiet", size = "sm", title = "Hosts" }),
			crumbs(c),
			if c.loading then spinner("Loading…") else ui.text({ ui.span("") }),
		}), "head"),
		keyed(ui.row({
			btn("Up", "up", { icon = "arrow-up", size = "sm", keys = { "backspace" } }),
			btn("Refresh", "refresh", { icon = "refresh", size = "sm", keys = { "r" } }),
			btn("Root", "root", { size = "sm", variant = "quiet" }),
		}), "nav"),
	}
	if c.err then
		table.insert(main, keyed(ui.card({ ui.span("Error", "error") }, { ui.text({ ui.span(c.err) }) }, { tone = "error" }), "err"))
	end
	table.insert(main, ui.node("table", {
		key = "files",
		cols = {
			{ id = "name", head = "Name", grow = 1, priority = 3 },
			{ id = "size", head = "Size", align = "end", priority = 2, mono = true },
			{ id = "mtime", head = "Modified", priority = 1, mono = true },
		},
		rows = rows,
		selectable = true,
		selected = c.sel,
		empty = if c.loading then "" else "Empty folder",
	}))
	table.insert(main, ui.text({
		ui.span("Double-click: open folder or edit file · ", "muted"),
		ui.span("right-click: download, upload, delete", "muted"),
	}))

	local busy = st.jobs > 0
	local dock = {
		keyed(ui.row({
			btn("Download all", "sync=down", { icon = "download", size = "sm", busy = st.active["Download all"] and true or nil, disabled = (not mapped) and "Set a local folder first" or nil }),
			btn("Upload all", "sync=up", { icon = "upload", size = "sm", busy = st.active["Upload all"] and true or nil, disabled = (not mapped) and "Set a local folder first" or nil }),
			btn("Compare", "compare", { size = "sm", busy = (st.active["Compare (remote → local)"] or st.active["Compare (local → remote)"]) and true or nil, disabled = (not mapped) and "Set a local folder first" or nil }),
			btn("Upload on save", "auto", { size = "sm", on = h.auto == true }),
		}), "sync"),
		keyed(ui.text({
			ui.span("Local: ", "muted"),
			ui.span(short_local(mapped), "path"),
			ui.span("  ⇄  ", "muted"),
			ui.span(rroot(h), "code"),
		}), "map"),
		keyed(ui.row({
			if busy then ui.node("spinner", { style = "dots" }) else ui.text({ ui.span("") }),
			status_line(st),
		}), "status"),
	}
	if #st.log > 0 then
		local tail = {}
		for i = math.max(1, #st.log - 120), #st.log do
			table.insert(tail, st.log[i])
		end
		table.insert(dock, keyed(ui.card({ ui.span("Log", "muted") }, {
			ui.code(table.concat(tail, "\n")),
		}, { collapsible = true, collapsed = not st.showlog }), "log"))
	end

	local layer = nil
	if st.confirm then
		local cf = st.confirm
		layer = ui.col({
			keyed(ui.card({ ui.span(cf.title, "strong") }, {
				ui.text({ ui.span(cf.text) }),
				ui.row({
					btn("Delete", "confirm", { variant = "danger" }),
					btn("Cancel", "dismiss", { variant = "quiet", keys = { "escape" } }),
				}),
			}, { role = "ftp-pane.confirm" }), "confirm"),
		})
	end

	return { main = ui.col(main), dock = ui.col(dock), layer = layer }
end

---------------------------------------------------------------- events

local function host_action(st, act: string, id: string?)
	local hosts = st.hosts
	local h = if id then find_host(hosts, id) else nil
	if act == "add" then
		begin_edit(st, nil)
	elseif act == "connect" and h then
		connect(st, h)
	elseif act == "edit" and h then
		begin_edit(st, h)
	elseif act == "duplicate" and h then
		begin_edit(st, h)
		st.edit.id = nil
		st.edit.hasPw = false
		st.edit.vals.name = (h.name or h.host) .. " copy"
		st.edit.cur.name = #st.edit.vals.name
	elseif act == "delete" and h then
		st.confirm = { title = "Delete host " .. (h.name or h.host) .. "?", text = "Removes the host and its saved password.", act = "delhost", value = h.id }
	end
end

local function file_action(st, act: string, name: string?)
	local c = st.conn
	if act == "hosts" then
		disconnect(st)
	elseif act == "up" then
		list(st, parent(c.cwd))
	elseif act == "refresh" then
		list(st, c.cwd)
	elseif act == "root" then
		list(st, rroot(c.h))
	elseif act == "sync" then
		if name == "down" then
			sync(st, "down", false)
		else
			sync(st, "up", false)
		end
	elseif act == "compare" then
		sync(st, "down", true)
		sync(st, "up", true)
	elseif act == "auto" then
		set_auto(st, not c.h.auto)
	elseif name then
		local e = entry(st, name)
		if not e then
			return
		end
		c.sel = name
		if act == "open" then
			activate(st, name)
		elseif act == "download" then
			download(st, e, false)
		elseif act == "upload" then
			upload(st, e)
		elseif act == "copy-path" then
			st.cx:copy(join(c.cwd, e.name))
			status(st, "Copied " .. join(c.cwd, e.name), nil)
		elseif act == "delete" then
			ask(st, "Delete " .. e.name .. "?", (if e.kind == "dir" then "Deletes the folder and everything in it on " else "Deletes the file on ") .. (c.h.name or c.h.host) .. ".", "delfile", e.name)
		end
	end
end

local function on_event(st, ev, cx)
	if ev.ev == "focus" and st.screen == "edit" then
		local f = string.match(ev.id or "", "%.f_([%w]+)%.v$")
		if f then
			st.edit.focus = f
			cx:frame({ { "focus", ev.id } })
		end
		return
	end
	if st.confirm and ev.ev == "action" then
		local cf = st.confirm
		st.confirm = nil
		if ev.act == "confirm" then
			if cf.act == "delhost" then
				remove_host(st, cf.value)
			elseif cf.act == "delfile" then
				local e = entry(st, cf.value)
				if e then
					delete(st, e)
				end
			end
		end
		return
	end
	if st.screen == "hosts" then
		if ev.ev == "select" then
			st.hsel = ev.item
		elseif ev.ev == "activate" then
			host_action(st, "connect", ev.item)
		elseif ev.ev == "action" then
			host_action(st, ev.act, ev.item)
		end
	elseif st.screen == "edit" then
		if ev.ev == "action" then
			if ev.act == "proto" then
				st.edit.proto = ev.value
			elseif ev.act == "save" then
				save_edit(st)
			elseif ev.act == "test" then
				test_edit(st)
			elseif ev.act == "pickremote" then
				pick_remote(st)
			elseif ev.act == "picklocal" then
				pick_local(st)
			elseif ev.act == "cancel" then
				st.edit = nil
				st.screen = "hosts"
			end
		end
	elseif st.screen == "pick" and st.pick then
		local p = st.pick
		if ev.ev == "select" then
			p.sel = ev.item
		elseif ev.ev == "activate" then
			pick_list(st, join(p.cwd, ev.item))
		elseif ev.ev == "action" then
			if ev.act == "up" then
				pick_list(st, parent(p.cwd))
			elseif ev.act == "home" then
				pick_list(st, "~")
			elseif ev.act == "rootdir" then
				pick_list(st, "/")
			elseif ev.act == "choose" then
				pick_done(st, true)
			elseif ev.act == "cancel" then
				pick_done(st, false)
			end
		end
	elseif st.screen == "browse" and st.conn then
		if ev.ev == "select" then
			st.conn.sel = ev.item
		elseif ev.ev == "activate" then
			st.conn.sel = ev.item
			activate(st, ev.item)
		elseif ev.ev == "toggle" and ev.id and string.find(ev.id, "log", 1, true) then
			st.showlog = not ev.collapsed
		elseif ev.ev == "action" then
			file_action(st, ev.act, ev.item or ev.value)
		end
	end
end

local function move_sel(list_, current, delta: number, idf)
	if #list_ == 0 then
		return nil
	end
	local idx = 0
	for i, x in list_ do
		if idf(x) == current then
			idx = i
		end
	end
	idx = math.clamp(idx + delta, 1, #list_)
	if idx == 0 then
		idx = 1
	end
	return idf(list_[idx])
end

local function on_key(st, key, cx)
	if st.confirm then
		if key.name == "escape" then
			st.confirm = nil
			return true
		elseif key.name == "enter" then
			on_event(st, { ev = "action", act = "confirm" }, cx)
			return true
		end
		return false
	end
	if st.screen == "pick" and st.pick then
		local p = st.pick
		local idf = function(e)
			return e.name
		end
		if key.name == "down" or key.name == "j" then
			p.sel = move_sel(p.dirs, p.sel, 1, idf)
		elseif key.name == "up" or key.name == "k" then
			p.sel = move_sel(p.dirs, p.sel, -1, idf)
		elseif (key.name == "enter" or key.name == "right") and p.sel then
			pick_list(st, join(p.cwd, p.sel))
		elseif key.name == "backspace" or key.name == "left" then
			pick_list(st, parent(p.cwd))
		elseif key.name == "escape" then
			pick_done(st, false)
		else
			return false
		end
		return true
	end
	if st.screen == "edit" then
		local e = st.edit
		if key.name == "escape" then
			st.edit = nil
			st.screen = "hosts"
			return true
		elseif key.name == "enter" then
			save_edit(st)
			return true
		elseif key.name == "tab" or key.name == "down" or key.name == "up" then
			local idx = 1
			for i, f in FIELDS do
				if f.id == e.focus then
					idx = i
				end
			end
			local back = key.shift or key.name == "up"
			idx = ((idx - 1 + (if back then -1 else 1)) % #FIELDS) + 1
			e.focus = FIELDS[idx].id
			cx:frame({ { "focus", "main.form.f_" .. e.focus .. ".v" } })
			return true
		end
		local f = e.focus
		local v, c, used = tf.key(e.vals[f], e.cur[f], key)
		if used then
			e.vals[f], e.cur[f] = v, c
			if f == "password" then
				e.pwTouched = true
			end
			return true
		end
		return false
	elseif st.screen == "hosts" then
		local idf = function(h)
			return h.id
		end
		if key.name == "down" or key.name == "j" then
			st.hsel = move_sel(st.hosts, st.hsel, 1, idf)
		elseif key.name == "up" or key.name == "k" then
			st.hsel = move_sel(st.hosts, st.hsel, -1, idf)
		elseif key.name == "enter" and st.hsel then
			host_action(st, "connect", st.hsel)
		elseif key.name == "e" and st.hsel then
			host_action(st, "edit", st.hsel)
		elseif key.name == "n" or key.name == "a" then
			host_action(st, "add", nil)
		else
			return false
		end
		return true
	elseif st.screen == "browse" and st.conn then
		local c = st.conn
		local idf = function(e)
			return e.name
		end
		if key.name == "down" or key.name == "j" then
			c.sel = move_sel(c.entries, c.sel, 1, idf)
		elseif key.name == "up" or key.name == "k" then
			c.sel = move_sel(c.entries, c.sel, -1, idf)
		elseif key.name == "enter" and c.sel then
			activate(st, c.sel)
		elseif key.name == "backspace" or key.name == "left" then
			list(st, parent(c.cwd))
		elseif key.name == "right" and c.sel then
			local e = entry(st, c.sel)
			if e and e.kind ~= "file" then
				activate(st, c.sel)
			end
		elseif key.name == "r" then
			list(st, c.cwd)
		elseif key.name == "escape" then
			disconnect(st)
		else
			return false
		end
		return true
	end
	return false
end

---------------------------------------------------------------- block

tern.block.define("panel", {
	font = "sans",
	init = function(cx, _args, saved)
		local st = {
			cx = cx,
			screen = "hosts",
			hosts = load_hosts(),
			hsel = nil,
			edit = nil,
			conn = nil,
			log = {},
			showlog = false,
			jobs = 0,
			active = {},
			msg = nil,
			tone = nil,
			confirm = nil,
			stopped = false,
		}
		if #st.hosts > 0 then
			st.hsel = st.hosts[1].id
		end
		if saved and saved.host then
			local h = find_host(st.hosts, saved.host)
			if h then
				st.hsel = h.id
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
	view = function(st, _cx)
		if st.screen == "pick" and st.pick then
			return pick_view(st)
		elseif st.screen == "edit" and st.edit then
			return edit_view(st)
		elseif st.screen == "browse" and st.conn then
			return browse_view(st)
		end
		return hosts_view(st)
	end,
	key = function(st, key, cx)
		return on_key(st, key, cx)
	end,
	event = function(st, ev, cx)
		on_event(st, ev, cx)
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
