local M = {}

local SERVICE = "tern-ftp-pane"

local function find_bin(name: string, dirs: { string }): string
	for _, d in dirs do
		local p = d .. "/" .. name
		if tern.fs.exists(p) then
			return p
		end
	end
	return name
end

M.bin = find_bin("lftp", { "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin" })
M.known_hosts = tern.plugin.data .. "/known_hosts"

function M.q(s: string): string
	local r = string.gsub(s, "\\", "\\\\")
	r = string.gsub(r, '"', '\\"')
	return '"' .. r .. '"'
end

function M.qp(p: string): string
	if p == "~" then
		return "~"
	end
	if string.sub(p, 1, 2) == "~/" then
		return "~/" .. M.q(string.sub(p, 3))
	end
	return M.q(p)
end

local function scrub(text: string, secret: string?): string
	if not secret or secret == "" then
		return text
	end
	local out, i = {}, 1
	while true do
		local a, b = string.find(text, secret, i, true)
		if not a then
			break
		end
		table.insert(out, string.sub(text, i, a - 1))
		table.insert(out, "••••")
		i = b + 1
	end
	table.insert(out, string.sub(text, i))
	return table.concat(out)
end

function M.default_port(proto: string): number
	return if proto == "sftp" then 22 else 21
end

local function preamble(h, pw: string?): { string }
	local lines = {
		"set cmd:interactive no",
		"set cmd:fail-exit yes",
		"set net:max-retries 2",
		"set net:timeout 20",
		"set net:reconnect-interval-base 3",
		"set xfer:clobber yes",
		"set xfer:use-temp-file yes",
		'set xfer:temp-file-name ".in.*"',
		"set sftp:auto-confirm no",
		"set ftp:passive-mode yes",
	}
	if h.proto == "ftp" then
		table.insert(lines, "set ftp:ssl-allow no")
	elseif h.proto == "ftps" then
		table.insert(lines, "set ftp:ssl-force yes")
		table.insert(lines, "set ftp:ssl-protect-data yes")
	end
	local scheme = if h.proto == "sftp" then "sftp" else "ftp"
	local port = h.port or M.default_port(h.proto)
	if h.proto == "sftp" then
		local ssh = "ssh -a -x -o StrictHostKeyChecking=yes -o 'UserKnownHostsFile=~/.ssh/known_hosts \"" .. M.known_hosts .. "\"'"
		if not (pw and pw ~= "") then
			ssh ..= " -o BatchMode=yes"
		end
		table.insert(lines, "set sftp:connect-program " .. M.q(ssh))
	end
	if pw and pw ~= "" then
		table.insert(lines, "open " .. M.q(scheme .. "://" .. h.host .. ":" .. tostring(port)))
		table.insert(lines, "user " .. M.q(h.user) .. " " .. M.q(pw))
	else
		table.insert(lines, "open -u " .. M.q(h.user .. ",") .. " " .. M.q(scheme .. "://" .. h.host .. ":" .. tostring(port)))
	end
	return lines
end

export type Result = { ok: boolean, out: string, err: string, message: string, hostkey: boolean?, cancelled: boolean? }

local function last_line(s: string): string?
	local last
	for line in string.gmatch(s, "[^\r\n]+") do
		if string.match(line, "%S") then
			last = line
		end
	end
	return last
end

function M.run(h, pw: string?, cmds: { string }, timeout_ms: number, cb: (Result) -> (), on_out: ((string) -> ())?): any
	local lines = preamble(h, pw)
	for _, c in cmds do
		table.insert(lines, c)
	end
	table.insert(lines, "bye")
	for _, l in lines do
		if string.find(l, "[%z\r\n]") then
			cb({ ok = false, out = "", err = "", message = "Names can't contain line breaks" })
			return nil
		end
	end
	local out, errs = {}, {}
	local finished, timed_out, cancelled = false, false, false
	local timer
	local ok, child = pcall(tern.process.spawn, { M.bin }, {
		stdout = function(line)
			line = scrub(line, pw)
			table.insert(out, line)
			if on_out then
				on_out(line)
			end
		end,
		stderr = function(line)
			table.insert(errs, scrub(line, pw))
		end,
		exit = function(res)
			finished = true
			if timer then
				timer:cancel()
			end
			local o = table.concat(out, "\n")
			local e = table.concat(errs, "\n")
			local success = res.status == 0
			local msg
			if cancelled then
				msg = "Stopped"
			elseif timed_out then
				msg = "Timed out"
			elseif success then
				msg = "Done"
			else
				msg = last_line(e) or last_line(o) or ("lftp exited " .. tostring(res.status))
			end
			local hostkey = not success and string.find(e, "Host key verification failed", 1, true) ~= nil
			cb({ ok = success, out = o, err = e, message = msg, hostkey = hostkey, cancelled = cancelled })
		end,
	})
	if not ok then
		cb({
			ok = false,
			out = "",
			err = tostring(child),
			message = "Can't start lftp (" .. M.bin .. "). Install it with: brew install lftp",
		})
		return nil
	end
	child:write(table.concat(lines, "\n") .. "\n")
	child:close_stdin()
	timer = tern.timer(timeout_ms, function()
		if not finished then
			timed_out = true
			child:kill("terminate")
		end
	end)
	return {
		stop = function()
			if not finished then
				cancelled = true
				child:kill("terminate")
			end
		end,
	}
end

export type Entry = { name: string, kind: string, size: number?, mtime: number? }

M.LIST = 'cls -1a --classify -s --block-size=1 --date "--time-style=+<%s>"'

function M.parse_list(out: string): { Entry }
	local entries = {}
	for line in string.gmatch(out, "[^\r\n]+") do
		local size, t, name = string.match(line, "^%s*(%d+)%s+<(%-?%d+)>%s(.+)$")
		if not size then
			t, name = string.match(line, "^%s*<(%-?%d+)>%s(.+)$")
		end
		if name then
			local kind = "file"
			local tail = string.sub(name, -1)
			if tail == "/" then
				kind = "dir"
				name = string.sub(name, 1, -2)
			elseif tail == "@" then
				kind = "link"
				name = string.sub(name, 1, -2)
			end
			if name ~= "." and name ~= ".." and name ~= "" and not string.find(name, "[/%c]") then
				table.insert(entries, {
					name = name,
					kind = kind,
					size = if size then tonumber(size) else nil,
					mtime = tonumber(t),
				})
			end
		end
	end
	table.sort(entries, function(a, b)
		local ad = a.kind == "dir"
		local bd = b.kind == "dir"
		if ad ~= bd then
			return ad
		end
		return string.lower(a.name) < string.lower(b.name)
	end)
	return entries
end

local SECURITY = "/usr/bin/security"

-- `security -w` prints passwords with non-ASCII characters or backslashes as bare
-- hex, which looks like any other password. `-g` marks them with 0x.
local function parse_password(text: string): string?
	local hex = string.match(text, "password: 0x(%x+)")
	if hex then
		local pw = string.gsub(hex, "%x%x", function(h)
			return string.char(tonumber(h, 16) :: number)
		end)
		return pw
	end
	return string.match(text, 'password: "(.*)"')
end

function M.secret_get(id: string, cb: (string?) -> ())
	local ok = pcall(function()
		tern.process.run({ SECURITY, "find-generic-password", "-s", SERVICE, "-a", id, "-g" }, { timeout_ms = 60000 }, function(r)
			if r.status == 0 then
				cb(parse_password(r.stderr or ""))
			else
				cb(nil)
			end
		end)
	end)
	if not ok then
		cb(nil)
	end
end

function M.secret_set(id: string, label: string, pw: string, cb: (boolean, string?) -> ())
	local argv
	if pw == "" then
		argv = { SECURITY, "delete-generic-password", "-s", SERVICE, "-a", id }
	else
		argv = { SECURITY, "add-generic-password", "-U", "-s", SERVICE, "-a", id, "-l", "FTP Pane: " .. label, "-w", pw }
	end
	local ok, err = pcall(function()
		tern.process.run(argv, { timeout_ms = 60000 }, function(r)
			if r.status == 0 or pw == "" then
				cb(true, nil)
			else
				cb(false, scrub(r.stderr, pw))
			end
		end)
	end)
	if not ok then
		cb(false, tostring(err))
	end
end

---------------------------------------------------------------- host keys

export type KeyInfo = { changed: string?, lines: { string }?, fingerprint: string? }

local function key_pattern(h): string
	local port = h.port or 22
	return if port == 22 then h.host else "[" .. h.host .. "]:" .. tostring(port)
end

local KEY_PREF = { "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa" }

local function find_in(files: { string }, pattern: string, i: number, cb: (string?) -> ())
	local f = files[i]
	if not f then
		cb(nil)
		return
	end
	if not tern.fs.exists(f) then
		find_in(files, pattern, i + 1, cb)
		return
	end
	tern.process.run({ "/usr/bin/ssh-keygen", "-F", pattern, "-f", f }, { timeout_ms = 10000 }, function(r)
		if r.status == 0 and string.find(r.stdout or "", "%S") then
			cb(f)
		else
			find_in(files, pattern, i + 1, cb)
		end
	end)
end

local function scan(h, v4: boolean, cb: ({ string }) -> ())
	local argv = { "/usr/bin/ssh-keyscan", "-T", "8", "-p", tostring(h.port or 22) }
	if v4 then
		table.insert(argv, "-4")
	end
	table.insert(argv, "--")
	table.insert(argv, h.host)
	tern.process.run(argv, { timeout_ms = 20000 }, function(r)
		local lines = {}
		for line in string.gmatch(r.stdout or "", "[^\r\n]+") do
			if string.sub(line, 1, 1) ~= "#" and string.find(line, "%S") then
				table.insert(lines, line)
			end
		end
		if #lines == 0 and not v4 then
			scan(h, true, cb)
		else
			cb(lines)
		end
	end)
end

-- After "Host key verification failed": a changed key names the file that
-- holds the old one; an unknown key comes back scanned, with a fingerprint.
function M.check_key(h, cb: (KeyInfo) -> ())
	local ok = pcall(function()
		local home = tern.getenv("HOME") or ""
		find_in({ home .. "/.ssh/known_hosts", M.known_hosts }, key_pattern(h), 1, function(found)
			if found then
				cb({ changed = found })
				return
			end
			scan(h, false, function(lines)
				if #lines == 0 then
					cb({})
					return
				end
				local best
				for _, t in KEY_PREF do
					for _, l in lines do
						if not best and string.find(l, " " .. t .. " ", 1, true) then
							best = l
						end
					end
				end
				best = best or lines[1]
				tern.process.run({ "/usr/bin/ssh-keygen", "-lf", "-" }, { stdin = best .. "\n", timeout_ms = 10000 }, function(r)
					local fp = string.match(r.stdout or "", "(SHA256:%S+)")
					local kind = string.match(r.stdout or "", "%((%w+)%)%s*$")
					cb({ lines = lines, fingerprint = if fp then (kind or "") .. " " .. fp else nil })
				end)
			end)
		end)
	end)
	if not ok then
		cb({})
	end
end

function M.trust(lines: { string }): boolean
	return pcall(function()
		pcall(tern.fs.mkdir, tern.plugin.data)
		local old = if tern.fs.exists(M.known_hosts) then tern.fs.read(M.known_hosts) else ""
		if old ~= "" and string.sub(old, -1) ~= "\n" then
			old ..= "\n"
		end
		tern.fs.write(M.known_hosts, old .. table.concat(lines, "\n") .. "\n")
	end)
end

return M
