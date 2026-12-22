tern.command({
	id = "open",
	title = "FTP: Open panel",
	icon = "server",
	run = function(cx)
		local pane = cx:new_block("ftp-pane.panel", nil, "beside")
		if not pane then
			cx:toast("error", "FTP Pane", "The ftp-pane plugin is not ready on this host")
		end
	end,
})

-- The panel's SSH button opens tern-ftp-pane:ssh?<command>; run it in a split below.
tern.route.link(function(link, cx)
	local enc = string.match(link.url, "^tern%-ftp%-pane:ssh%?(.+)$")
	if not enc then
		return nil
	end
	local cmd = string.gsub(enc, "%%(%x%x)", function(h)
		return string.char(tonumber(h, 16))
	end)
	cx.layout:split(link.pane, "down", { command = cmd })
	return { handled = true }
end)
