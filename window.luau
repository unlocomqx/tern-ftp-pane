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
