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
		"set sftp:auto-confirm yes",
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
	if pw and pw ~= "" then
		table.insert(lines, "open " .. M.q(scheme .. "://" .. h.host .. ":" .. tostring(port)))
		table.insert(lines, "user " .. M.q(h.user) .. " " .. M.q(pw))
	else
		if h.proto == "sftp" then
			table.insert(lines, 'set sftp:connect-program "ssh -a -x -o BatchMode=yes"')
		end
		table.insert(lines, "open -u " .. M.q(h.user .. ",") .. " " .. M.q(scheme .. "://" .. h.host .. ":" .. tostring(port)))
	end
	return lines
end

export type Result = { ok: boolean, out: string, err: string, message: string }

local function last_line(s: string): string?
	local last
	for line in string.gmatch(s, "[^\r\n]+") do
		if string.match(line, "%S") then
			last = line
		end
	end
	return last
end

function M.run(h, pw: string?, cmds: { string }, timeout_ms: number, cb: (Result) -> ())
	local lines = preamble(h, pw)
	for _, c in cmds do
		table.insert(lines, c)
	end
	table.insert(lines, "bye")
	local ok, err = pcall(function()
		tern.process.run({ M.bin }, { stdin = table.concat(lines, "\n") .. "\n", timeout_ms = timeout_ms }, function(r)
			local out = scrub(r.stdout or "", pw)
			local e = scrub(r.stderr or "", pw)
			local success = r.status == 0
			local msg
			if r.timed_out then
				msg = "Timed out"
			elseif success then
				msg = "Done"
			else
				msg = last_line(e) or last_line(out) or ("lftp exited " .. tostring(r.status))
			end
			cb({ ok = success, out = out, err = e, message = msg })
		end)
	end)
	if not ok then
		cb({
			ok = false,
			out = "",
			err = tostring(err),
			message = "Can't start lftp (" .. M.bin .. "). Install it with: brew install lftp",
		})
	end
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
			if name ~= "." and name ~= ".." and name ~= "" then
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

function M.secret_get(id: string, cb: (string?) -> ())
	local ok = pcall(function()
		tern.process.run({ SECURITY, "find-generic-password", "-s", SERVICE, "-a", id, "-w" }, { timeout_ms = 60000 }, function(r)
			if r.status == 0 then
				local pw = string.gsub(r.stdout, "\r?\n$", "")
				cb(pw)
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

return M
