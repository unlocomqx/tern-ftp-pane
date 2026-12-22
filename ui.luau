-- The panel, drawn in the window with Tern's kit. Text fields are real fields:
-- Tern handles typing, selection and shortcuts; this file only reads values.
local kit = tern.kit
local view = kit.view()

local M = nil
local drafts = {}
local draftRev = nil
local pickRev = 0
local function newSel()
	return { set = {}, cursor = nil, anchor = nil }
end
local sel = { hosts = newSel(), browse = newSel(), pick = nil }
local sorts = { hosts = { col = "used", dir = "desc" }, browse = { col = "name", dir = "asc" } }
local sortsLoaded = false
local showLog = false
local lastScreen = nil
local focusKey = nil
local paneKey = nil
local pendingConfirm = nil
local lastEditRev = nil
local prompt = nil
local lastAskRev = nil
local lastCwd = nil
local draw
local openPrompt

local function send(u, scope: string, act: string, value: string?)
	u.send(scope, act, value or "")
end

local function encodeDraft(): string
	local lines = {}
	for k, v in drafts do
		local clean = string.gsub(tostring(v), "[\r\n]", " ")
		table.insert(lines, k .. "\t" .. clean)
	end
	return table.concat(lines, "\n")
end

local function syncDrafts()
	local e = M.edit
	if not e then
		return
	end
	if e.rev ~= draftRev then
		draftRev = e.rev
		pickRev = 0
		drafts = {
			proto = e.proto,
			pwTouched = "0",
			password = "",
			auto = if e.auto then "1" else "0",
			guard = if e.guard then "1" else "0",
		}
		for k, v in e.vals do
			drafts[k] = v
		end
	end
	if e.picked and e.picked.rev ~= pickRev then
		pickRev = e.picked.rev
		drafts[e.picked.field] = e.picked.value
	end
end

---------------------------------------------------------------- pieces

local function spinner(parent, key: string)
	return kit.el(parent, key, "span", { class = "fp-spin", role = "progressbar", ["aria-label"] = "Working" })
end

-- A button that shows a spinner in place of its icon while `busy`.
local function button(parent, key: string, caption: string?, icon: string?, opts)
	opts = opts or {}
	local cls = "btn sm"
	if opts.variant then
		cls ..= " " .. opts.variant
	end
	if opts.disabled or opts.busy then
		cls ..= " dis"
	end
	local props = {
		class = cls,
		title = opts.title,
		disabled = (opts.disabled or opts.busy) and true or nil,
		["aria-disabled"] = (opts.disabled or opts.busy) and "true" or nil,
		["aria-busy"] = opts.busy and "true" or nil,
		["aria-pressed"] = if opts.pressed ~= nil then (if opts.pressed then "true" else "false") else nil,
		on = opts.click and { click = opts.click } or nil,
	}
	if opts.busy then
		local b = kit.el(parent, key, "button", props)
		spinner(b, "s")
		if caption then
			kit.el(b, "l", "span", { class = "lbl", text = caption })
		end
		return b
	end
	return kit.button(parent, key, props, icon, caption)
end

-- An editable path: Return goes there, Esc returns to the list. ⌃Space opens
-- a completion popover of subfolders that filters as you type, like Tern's.
local addr = { browse = { cwd = nil, text = nil }, pick = { cwd = nil, text = nil } }
local comp = { scope = nil, open = false, base = nil, items = nil, sel = 1, loading = false, err = nil, moved = false }
local lastCompRev = nil
local COMPLETE_KEYS = table.freeze({ "⌃", "Space" })
local fieldKey = {}
local compList = {}

local function splitTyped(t: string): (string, string)
	local cut = 0
	for i = #t, 1, -1 do
		if string.sub(t, i, i) == "/" then
			cut = i
			break
		end
	end
	return string.sub(t, 1, cut), string.sub(t, cut + 1)
end

local function compMatches(text: string)
	local _, prefix = splitTyped(text)
	local p = string.lower(prefix)
	local starts, contains = {}, {}
	for _, it in comp.items or {} do
		local n = string.lower(it.name)
		if p == "" or string.sub(n, 1, #p) == p then
			table.insert(starts, it)
		elseif string.find(n, p, 1, true) then
			table.insert(contains, it)
		end
	end
	for _, it in contains do
		table.insert(starts, it)
	end
	return starts
end

local function compRequest(u, scope: string, base: string)
	comp.base, comp.items, comp.loading, comp.err, comp.sel, comp.moved = base, nil, true, nil, 1, false
	send(u, scope, "complete", base)
end

local function compClose(u)
	if comp.open then
		comp.open = false
		view.render(u, "", nil, draw)
	end
end

-- Fills in a folder and keeps the popover open on its subfolders.
local function compAccept(u, name: string)
	local scope = comp.scope
	local a = addr[scope]
	a.text = comp.base .. name .. "/"
	compRequest(u, scope, a.text)
	view.render(u, "", nil, draw)
	u.focus(fieldKey[scope])
end

local function addressBar(parent, scope: string, cwd: string, listKey: () -> string?)
	local a = addr[scope]
	if a.cwd ~= cwd then
		a.cwd, a.text = cwd, nil
		if comp.scope == scope then
			comp.open = false
		end
	end
	local open = comp.open and comp.scope == scope
	local function back(u)
		local k = listKey()
		if k then
			u.focus(k)
		end
	end
	local well = kit.el(parent, "addr", "div", { class = "fld mono fp-addr" })
	local keys = { escape = "back", ["ctrl+space"] = "complete" }
	if open then
		keys.up, keys.down = "prev", "next"
	end
	local text = a.text or cwd
	local box = kit.el(well, "box", "div", { class = "fp-addr-box", title = text })
	local input = kit.field(box, "in", {
		class = "fld-in",
		type = "text",
		value = text,
		spellcheck = "false",
		placeholder = "Path",
		["aria-label"] = "Remote path",
		["aria-expanded"] = if open then "true" else "false",
		keys = keys,
		on = {
			input = function(u, ev)
				a.text = ev.value
				if comp.open and comp.scope == scope then
					local base = splitTyped(ev.value)
					if base ~= comp.base then
						compRequest(u, scope, base)
					end
					comp.sel = 1
					view.render(u, "", nil, draw)
				end
			end,
			submit = function(u, ev)
				if comp.open and comp.scope == scope then
					local _, prefix = splitTyped(ev.value)
					local m = compMatches(ev.value)[comp.sel]
					if m and (prefix ~= "" or comp.moved) then
						a.text = ev.value
						compAccept(u, m.name)
						return
					end
				end
				a.text = nil
				comp.open = false
				send(u, scope, "go", ev.value)
				back(u)
			end,
			shortcut = function(u, ev)
				local act = ev.value
				local cur = a.text or cwd
				if act == "complete" then
					if open then
						compClose(u)
					else
						comp.scope, comp.open = scope, true
						compRequest(u, scope, (splitTyped(cur)))
						view.render(u, "", nil, draw)
					end
				elseif act == "prev" or act == "next" then
					local n = #compMatches(cur)
					if n > 0 then
						comp.moved = true
						comp.sel = ((comp.sel - 1 + (if act == "next" then 1 else -1)) % n) + 1
						view.render(u, "", nil, draw)
						local list = compList[scope]
						if list then
							u.scroll_into_view(kit.key(list, tostring(comp.sel)), "nearest")
						end
					end
				elseif open then
					compClose(u)
				else
					a.text = nil
					view.render(u, "", nil, draw)
					back(u)
				end
			end,
		},
	})
	fieldKey[scope] = input.key
	local headPart, tailPart = string.match(text, "^(.+)(/[^/]+)/?$")
	local shown = kit.el(box, "view", "div", { class = "fp-addr-view", ["aria-hidden"] = "true" })
	kit.el(shown, "h", "span", { class = "fp-addr-head", text = headPart or "" })
	kit.el(shown, "t", "span", { class = "fp-addr-tail", text = tailPart or text })
	if not open then
		local hint = kit.el(well, "hint", "span", { class = "fp-addr-hint", title = "Complete folder names", ["aria-hidden"] = "true" })
		kit.kbds(hint, "k", COMPLETE_KEYS)
	end
	if open then
		-- Tab can't be claimed: this stop right after the field takes it,
		-- fills in the highlighted folder and hands focus back.
		kit.el(well, "tab", "span", {
			class = "fp-tabstop",
			tabindex = "0",
			["aria-hidden"] = "true",
			on = { focus = function(u)
				local m = compMatches(a.text or cwd)[comp.sel]
				if m then
					compAccept(u, m.name)
				else
					u.focus(fieldKey[scope])
				end
			end },
		})
	end

	if open then
		local pop = kit.el(well, "comp", "div", {
			class = "fp-comp",
			layer = "popover",
			anchor = { target = well.key, side = "below", gap = 4, margin = 8, dismiss = true },
			on = { dismiss = compClose },
		})
		local matches = compMatches(text)
		local q = kit.el(pop, "q", "div", { class = "fp-comp-q" })
		kit.glyph(q, "i", "search", "ico")
		kit.el(q, "t", "span", { class = "fp-comp-text mono", text = text })
		kit.el(q, "n", "span", { class = "fp-comp-n", text = if comp.loading then "" else tostring(#matches) })
		local list = kit.el(pop, "list", "div", { class = "fp-comp-list", role = "listbox" })
		compList[scope] = list
		if comp.loading then
			local row = kit.el(list, "wait", "div", { class = "fp-comp-note" })
			spinner(row, "s")
			kit.el(row, "t", "span", { text = "Listing…" })
		elseif comp.err then
			kit.el(list, "err", "div", { class = "fp-comp-note bad", text = comp.err })
		elseif #matches == 0 then
			kit.el(list, "none", "div", { class = "fp-comp-note", text = "No matching folders" })
		end
		if not comp.loading then
			for i, m in matches do
				if i > 200 then
					break
				end
				local name = m.name
				local row = kit.el(list, tostring(i), "div", {
					class = if i == comp.sel then "fp-comp-row sel" else "fp-comp-row",
					role = "option",
					["aria-selected"] = if i == comp.sel then "true" else "false",
					on = { click = function(u)
						compAccept(u, name)
					end },
				})
				kit.glyph(row, "i", if m.kind == "link" then "link" else "folder", "ico")
				kit.el(row, "t", "span", { class = "mono", text = name })
			end
		end
	end
	return input
end

-- A listing came back: show it if the popover still wants that folder.
local function takeCompletion()
	local c = M.complete
	if not c or c.rev == lastCompRev then
		return
	end
	lastCompRev = c.rev
	if comp.open and c.scope == comp.scope and c.base == comp.base then
		comp.items, comp.err, comp.loading = c.items, c.err, false
	end
end

local function statusLine(parent)
	if M.xfers and #M.xfers > 0 then
		local list = kit.el(parent, "xfers", "div", { class = "fp-xfers" })
		for _, x in M.xfers do
			local row = kit.el(list, "x" .. x.id, "div", { class = "fp-xfer" })
			spinner(row, "spin")
			kit.el(row, "t", "span", { class = "fp-xfer-text mono", text = x.text })
			button(row, "stop", "Stop", "stop", { variant = "quiet", title = "Stop this transfer", click = function(u)
				send(u, "browse", "stop", x.id)
			end })
		end
		return
	end
	local row = kit.el(parent, "status", "div", { class = "fp-status" })
	if M.jobs > 0 then
		spinner(row, "spin")
	end
	kit.el(row, "msg", "span", { class = "fp-msg " .. (M.tone or "muted"), text = M.msg or "" })
end

local function head(parent, title: string, sub: string?)
	local h = kit.el(parent, "head", "header", { class = "fp-head" })
	kit.el(h, "t", "h2", { class = "fp-title", text = title })
	if sub then
		kit.el(h, "s", "span", { class = "fp-sub mono", text = sub })
	end
	return h
end

local function iconCell(icon: string)
	return function(cell, row, col, val)
		if col.id == "name" then
			kit.glyph(cell, "i", row.icon or icon, "ico fp-ico")
		end
		kit.el(cell, "t", "span", { text = tostring(val or "") })
	end
end

---------------------------------------------------------------- selection
-- Like Tern's Files pane: click selects one, ⌘-click toggles, ⇧-click and
-- ⇧↑/↓ extend from the anchor, ⌘A selects all, Esc clears.

local function indexOf(rows, id): number?
	for i, r in rows do
		if r.id == id then
			return i
		end
	end
	return nil
end

local function selPrune(s, rows)
	local keep = {}
	for _, r in rows do
		if s.set[r.id] then
			keep[r.id] = true
		end
	end
	s.set = keep
	if s.cursor and not indexOf(rows, s.cursor) then
		s.cursor, s.anchor = nil, nil
	end
end

local function selIds(s, rows): { string }
	local out = {}
	for _, r in rows do
		if s.set[r.id] then
			table.insert(out, r.id)
		end
	end
	return out
end

local function selRange(s, rows, a: number, b: number)
	s.set = {}
	for i = math.min(a, b), math.max(a, b) do
		s.set[rows[i].id] = true
	end
end

local function selTo(s, rows, id, extend: boolean)
	if extend then
		local a = indexOf(rows, s.anchor or s.cursor or id) or 1
		selRange(s, rows, a, indexOf(rows, id) or a)
	else
		s.set = { [id] = true }
		s.anchor = id
	end
	s.cursor = id
end

local function selClick(s, rows, id, ev)
	if ev and ev.shift then
		selTo(s, rows, id, true)
	elseif ev and ev.primary then
		s.set[id] = if s.set[id] then nil else true
		s.cursor, s.anchor = id, id
	else
		selTo(s, rows, id, false)
	end
end

-- Sorts `rows` by `sort.col`. `key(row, col)` gives the value to compare;
-- `group(row)` (lower first) stays fixed whatever the direction.
local function sortRows(rows, sort, key, group)
	local desc = sort.dir == "desc"
	table.sort(rows, function(a, b)
		if group then
			local ga, gb = group(a), group(b)
			if ga ~= gb then
				return ga < gb
			end
		end
		local ka, kb = key(a, sort.col), key(b, sort.col)
		if ka == kb then
			local na = if a.cells and a.cells.name then a.cells.name else a.id
			local nb = if b.cells and b.cells.name then b.cells.name else b.id
			return string.lower(na) < string.lower(nb)
		end
		if desc then
			return ka > kb
		end
		return ka < kb
	end)
end

local DESC_FIRST = { used = true, mtime = true, size = true }

local function toggleSort(sort, col: string)
	if sort.col == col then
		sort.dir = if sort.dir == "asc" then "desc" else "asc"
	else
		sort.col, sort.dir = col, if DESC_FIRST[col] then "desc" else "asc"
	end
end

local SEL_KEYS = table.freeze({
	up = "sel.prev",
	down = "sel.next",
	home = "sel.first",
	["end"] = "sel.last",
	["shift+up"] = "sel.prev+",
	["shift+down"] = "sel.next+",
	["shift+home"] = "sel.first+",
	["shift+end"] = "sel.last+",
	["cmd+a"] = "sel.all",
	enter = "sel.open",
})

-- A table with a multi-row selection `s`. `opts`: columns, rows, empty, cell,
-- keys (extra chords), onKey(u, action, ids), onActivate(u, id),
-- onChange(u), onMenu(u, ids, ev, cellKey), onMenuPick(u, ids, choice).
local function selTable(parent, key: string, class: string, s, opts)
	local rows = opts.rows
	selPrune(s, rows)
	local keys = table.clone(SEL_KEYS)
	for k, v in opts.keys or {} do
		keys[k] = v
	end
	local body
	local box
	box = kit.el(parent, key, "div", {
		class = "sf-table selectable " .. class,
		tabindex = "0",
		keys = keys,
		on = { contextmenu = if opts.blankMenu then function(u, ev)
			if next(s.set) then
				s.set = {}
				opts.onChange(u)
			end
			u.menu(box.key, opts.blankMenu, { x = ev.clientX, y = ev.clientY })
		end else nil, menu = if opts.onBlankPick then function(u, ev)
			if ev.value and ev.value ~= "" then
				opts.onBlankPick(u, ev.value)
			end
		end else nil, shortcut = function(u, ev)
			local act = ev.value
			if string.sub(act, 1, 4) ~= "sel." then
				if opts.onKey then
					opts.onKey(u, act, selIds(s, rows))
				end
				return
			end
			local n = #rows
			if n == 0 then
				return
			end
			if act == "sel.all" then
				s.set = {}
				for _, r in rows do
					s.set[r.id] = true
				end
				s.anchor = s.anchor or rows[1].id
				s.cursor = s.cursor or rows[1].id
				opts.onChange(u)
				return
			end
			if act == "sel.open" then
				if s.cursor and opts.onActivate then
					opts.onActivate(u, s.cursor)
				end
				return
			end
			local extend = string.sub(act, -1) == "+"
			local base = if extend then string.sub(act, 1, -2) else act
			local at = indexOf(rows, s.cursor)
			local i
			if base == "sel.first" then
				i = 1
			elseif base == "sel.last" then
				i = n
			elseif base == "sel.next" then
				i = if at then math.min(at + 1, n) else 1
			else
				i = if at then math.max(at - 1, 1) else n
			end
			selTo(s, rows, rows[i].id, extend)
			u.scroll_into_view(kit.key(body, rows[i].id), "nearest")
			opts.onChange(u)
		end },
	})
	local tbl = kit.el(box, "tbl", "div", { class = "sf-tbl", role = "table", ["aria-multiselectable"] = "true" })
	local headRow = kit.el(tbl, "head", "div", { class = "sf-tbl-row head", role = "row" })
	local sort = opts.sort
	for _, col in opts.columns do
		local sorted = sort ~= nil and sort.col == col.id
		local cls = "sf-tbl-h" .. (if col.align == "end" then " ta-end" else "")
		if sort then
			cls ..= " fp-sortable" .. (if sorted then " on" else "")
		end
		local h = kit.el(headRow, col.id, "div", {
			class = cls,
			role = "columnheader",
			["aria-sort"] = if sorted then (if sort.dir == "asc" then "ascending" else "descending") else nil,
			on = if sort then { click = function(u)
				toggleSort(sort, col.id)
				if opts.sortName then
					u.send("ui", "sort", opts.sortName .. ":" .. sort.col .. ":" .. sort.dir)
				end
				opts.onChange(u)
			end } else nil,
		})
		kit.el(h, "l", "span", { text = col.head })
		if sorted then
			kit.el(h, "a", "span", { class = "fp-arrow", text = if sort.dir == "asc" then "↑" else "↓" })
		end
	end
	body = kit.el(tbl, "body", "div", { class = "sf-tbl-body", role = "rowgroup" })
	if #rows == 0 then
		if opts.empty and opts.empty ~= "" then
			kit.el(body, "empty", "div", { class = "sf-tbl-empty", text = opts.empty })
		end
		return box
	end
	for ri, row in rows do
		local rid = row.id
		local on = s.set[rid] == true
		local cls = "sf-tbl-row"
		if on then
			cls ..= " sel"
		end
		if rid == s.cursor then
			cls ..= " cur"
		end
		if ri == #rows then
			cls ..= " last"
		end
		local r = kit.el(body, rid, "div", {
			class = cls,
			role = "row",
			["aria-selected"] = if on then "true" else "false",
			on = {
				click = function(u, ev)
					selClick(s, rows, rid, ev)
					opts.onChange(u)
				end,
				dblclick = function(u)
					if opts.onActivate then
						opts.onActivate(u, rid)
					end
				end,
				contextmenu = function(u, ev)
					if not s.set[rid] then
						selTo(s, rows, rid, false)
						opts.onChange(u)
					end
					if opts.onMenu then
						opts.onMenu(u, selIds(s, rows), ev, kit.key(body, rid))
					end
				end,
				menu = function(u, ev)
					if opts.onMenuPick and ev.value and ev.value ~= "" then
						opts.onMenuPick(u, selIds(s, rows), ev.value)
					end
				end,
			},
		})
		for _, col in opts.columns do
			local cCls = "sf-tbl-c" .. (if col.align == "end" then " ta-end" else "") .. (if col.mono then " mono" else "")
			local cell = kit.el(r, col.id, "div", { class = cCls, role = "cell" })
			local val = row.cells[col.id]
			if col.id == "name" then
				kit.glyph(cell, "i", row.icon, "ico fp-ico")
			end
			kit.el(cell, "t", "span", { text = tostring(val or "") })
		end
	end
	return box
end

local function plural(n: number, one: string, many: string): string
	return n .. " " .. (if n == 1 then one else many)
end

---------------------------------------------------------------- screens

local HOST_MENU = {
	{ id = "connect", label = "Connect", icon = "plug" },
	{ id = "edit", label = "Edit", icon = "pen" },
	{ id = "duplicate", label = "Duplicate", icon = "copy" },
	{ id = "delete", label = "Delete", icon = "trash", destructive = true },
}

local function confirmDelete(u, title: string, scope: string, act: string, ids: { string })
	pendingConfirm = { scope = scope, act = act, id = table.concat(ids, "\n") }
	u.confirm(paneKey, { title = title, confirm = "Delete", destructive = true })
end

local function hostName(id: string): string
	for _, h in M.hosts do
		if h.id == id then
			return h.name
		end
	end
	return id
end

local function hostAction(u, ids: { string }, act: string)
	if #ids == 0 then
		return
	end
	if act == "delete" then
		local title = if #ids == 1
			then "Delete host " .. hostName(ids[1]) .. "? Its saved password is removed too."
			else "Delete " .. #ids .. " hosts? Their saved passwords are removed too."
		confirmDelete(u, title, "hosts", "delete", ids)
	elseif #ids == 1 then
		send(u, "hosts", act, ids[1])
	end
end

local function drawHosts(root)
	local top = head(root, "FTP hosts")
	button(top, "add", "Add host", "plus", { variant = "accent", click = function(u)
		send(u, "hosts", "add")
	end })
	local rows = {}
	for _, h in M.hosts do
		table.insert(rows, {
			id = h.id,
			icon = "server",
			used = h.used or 0,
			cells = { name = h.name, addr = h.addr, map = h.map, used = h.usedText },
		})
	end
	local byUsed = sorts.hosts.col == "used"
	sortRows(rows, sorts.hosts, function(r, col)
		if col == "used" then
			return r.used
		end
		return string.lower(tostring(r.cells[col] or ""))
	end, if byUsed then function(r)
		return if r.used > 0 then 0 else 1
	end else nil)
	local s = sel.hosts
	local function redraw(u)
		view.render(u, "", nil, draw)
	end
	local tbl = selTable(root, "hosts", "fp-table fp-hosts", s, {
		rows = rows,
		sort = sorts.hosts,
		sortName = "hosts",
		columns = {
			{ id = "name", head = "Name" },
			{ id = "addr", head = "Address", mono = true },
			{ id = "map", head = "Local folder", mono = true },
			{ id = "used", head = "Last used", align = "end" },
		},
		empty = "No hosts yet. Add one to start.",
		keys = { escape = "clear", ["cmd+backspace"] = "delete", ["cmd+delete"] = "delete" },
		onChange = redraw,
		onKey = function(u, act, ids)
			if act == "clear" then
				s.set = {}
				redraw(u)
			else
				hostAction(u, ids, act)
			end
		end,
		onActivate = function(u, id)
			send(u, "hosts", "connect", id)
		end,
		onMenu = function(u, ids, ev, at)
			local menu = HOST_MENU
			if #ids > 1 then
				menu = { { id = "delete", label = "Delete " .. #ids .. " hosts", icon = "trash", destructive = true } }
			end
			u.menu(at, menu, { x = ev.clientX, y = ev.clientY })
		end,
		onMenuPick = function(u, ids, act)
			hostAction(u, ids, act)
		end,
	})
	focusKey = tbl.key
	local ids = selIds(s, rows)
	local one = #ids == 1
	local bar = kit.el(root, "bar", "div", { class = "fp-bar fp-acts" })
	button(bar, "connect", "Connect", "plug", { disabled = not one, click = function(u)
		hostAction(u, ids, "connect")
	end })
	button(bar, "edit", "Edit", "pen", { disabled = not one, click = function(u)
		hostAction(u, ids, "edit")
	end })
	button(bar, "dup", "Duplicate", "copy", { variant = "quiet", disabled = not one, click = function(u)
		hostAction(u, ids, "duplicate")
	end })
	button(bar, "del", "Delete", "trash", { variant = "quiet", disabled = #ids == 0, click = function(u)
		hostAction(u, ids, "delete")
	end })
	if #ids > 1 then
		kit.el(bar, "count", "span", { class = "fp-count", text = plural(#ids, "host", "hosts") .. " selected" })
	end
	kit.el(root, "hint", "p", { class = "fp-hint", text = "Double-click or Return to connect · ⌘/⇧-click or ⌘A to select more · right-click for more" })
	statusLine(root)
end

-- A labelled checkbox with a hint under it.
local function checkRow(parent, key: string, label: string, hint: string, on: boolean, click)
	local row = kit.el(parent, key, "button", {
		class = "fp-check" .. (if on then " on" else ""),
		type = "button",
		role = "checkbox",
		["aria-checked"] = if on then "true" else "false",
		on = { click = click },
	})
	local box = kit.el(row, "box", "span", { class = "fp-box" })
	if on then
		kit.glyph(box, "i", "check", "ico")
	end
	local txt = kit.el(row, "txt", "span", { class = "fp-check-txt" })
	kit.el(txt, "l", "span", { class = "fp-check-l", text = label })
	kit.el(txt, "h", "span", { class = "fp-help", text = hint })
	return row
end

local function drawEdit(root)
	local e = M.edit
	head(root, if e.isNew then "New host" else "Edit host")
	local protos = kit.el(root, "proto", "div", { class = "fp-bar fp-proto", role = "radiogroup", ["aria-label"] = "Protocol" })
	for _, p in { { "sftp", "SFTP" }, { "ftp", "FTP" }, { "ftps", "FTPS" } } do
		local id = p[1]
		local on = drafts.proto == id
		kit.button(protos, id, {
			class = if on then "btn sm on" else "btn sm quiet",
			role = "radio",
			["aria-checked"] = if on then "true" else "false",
			on = { click = function(u)
				drafts.proto = id
				view.render(u, "", nil, draw)
			end },
		}, nil, p[2])
	end
	local form = kit.el(root, "form", "div", { class = "fp-form" })
	local first = nil
	for _, f in M.fields do
		local row = kit.el(form, f.id, "label", { class = if f.wide then "fp-field wide" else "fp-field" })
		kit.el(row, "l", "span", { class = "fp-label", text = f.label })
		local well = kit.el(row, "w", "div", { class = if f.mono then "fld mono" else "fld" })
		local placeholder = nil
		local hint = f.hint
		if f.id == "password" then
			placeholder = if e.hasPw then "Saved in Keychain · type to replace" else nil
			hint = "Kept in the macOS Keychain. Blank with SFTP: use your SSH keys"
		end
		local fid = f.id
		local input = kit.field(well, "in", {
			class = "fld-in",
			type = if f.secret then "password" else "text",
			value = drafts[fid] or "",
			placeholder = placeholder,
			spellcheck = "false",
			keys = { escape = "cancel" },
			on = {
				input = function(_u, ev)
					drafts[fid] = ev.value
					if fid == "password" then
						drafts.pwTouched = "1"
					end
				end,
				submit = function(u, ev)
					drafts[fid] = ev.value
					send(u, "edit", "save", encodeDraft())
				end,
				shortcut = function(u)
					send(u, "edit", "cancel")
				end,
			},
		})
		first = first or input.key
		if fid == "remote" then
			button(well, "pick", "Browse", "folder", { variant = "quiet", title = "Browse remote folders", click = function(u)
				send(u, "edit", "pickremote", encodeDraft())
			end })
		elseif fid == "local" then
			button(well, "pick", "Choose", "folder", { variant = "quiet", busy = e.pickingLocal, title = "Choose a local folder", click = function(u)
				send(u, "edit", "picklocal", encodeDraft())
			end })
		end
		if hint then
			kit.el(row, "h", "span", { class = "fp-help", text = hint })
		end
	end
	focusKey = first
	local opts = kit.el(root, "opts", "div", { class = "fp-opts" })
	checkRow(opts, "auto", "Upload on save", "Send files to the server when you save them in the local folder, or files opened from the panel", drafts.auto == "1", function(u)
		drafts.auto = if drafts.auto == "1" then "0" else "1"
		view.render(u, "", nil, draw)
	end)
	checkRow(opts, "guard", "Warn before overwriting", "Ask before an upload replaces a file that changed on the server since you downloaded it", drafts.guard == "1", function(u)
		drafts.guard = if drafts.guard == "1" then "0" else "1"
		view.render(u, "", nil, draw)
	end)
	local result = kit.el(root, "result", "div", { class = "fp-status" })
	if e.testing then
		spinner(result, "spin")
		kit.el(result, "t", "span", { class = "fp-msg muted", text = "Testing connection…" })
	elseif e.test then
		kit.el(result, "t", "span", { class = "fp-msg " .. e.test.tone, text = e.test.text })
	end
	local bar = kit.el(root, "bar", "div", { class = "fp-bar fp-acts" })
	button(bar, "save", "Save", "check", { variant = "accent", click = function(u)
		send(u, "edit", "save", encodeDraft())
	end })
	button(bar, "test", "Test connection", "plug", { busy = e.testing, click = function(u)
		send(u, "edit", "test", encodeDraft())
	end })
	button(bar, "cancel", "Cancel", nil, { variant = "quiet", click = function(u)
		send(u, "edit", "cancel")
	end })
end

local function drawPick(root)
	local p = M.pick
	local top = head(root, "Choose remote folder", p.host)
	if p.loading then
		spinner(top, "spin")
	end
	local nav = kit.el(root, "nav", "div", { class = "fp-bar fp-nav" })
	button(nav, "up", "Up", "arrow-up", { click = function(u)
		send(u, "pick", "up")
	end })
	button(nav, "home", "Login folder", "user", { variant = "quiet", click = function(u)
		send(u, "pick", "home")
	end })
	button(nav, "root", "/", nil, { variant = "quiet", click = function(u)
		send(u, "pick", "rootdir")
	end })
	local tblKey
	local addrIn = addressBar(nav, "pick", p.cwd, function()
		return tblKey
	end)
	if p.err then
		kit.el(root, "err", "div", { class = "fp-err", text = p.err })
	end
	local rows = {}
	for _, d in p.dirs do
		table.insert(rows, { id = d.name, icon = if d.kind == "link" then "link" else "folder", cells = { name = d.name } })
	end
	local tbl = kit.table(root, "dirs", {
		class = "sf-table fp-table",
		keys = { backspace = "up", escape = "cancel", ["cmd+l"] = "address" },
		on = { shortcut = function(u, ev)
			if ev.value == "address" then
				u.focus(addrIn.key)
			else
				send(u, "pick", ev.value)
			end
		end },
	}, { { id = "name", head = "Folder" } }, rows, {
		selected = sel.pick,
		empty = if p.loading then "" else "No subfolders",
		onSelect = function(u, id)
			sel.pick = id
			view.render(u, "", nil, draw)
		end,
		onActivate = function(u, id)
			sel.pick = nil
			send(u, "pick", "open", id)
		end,
		cell = iconCell("folder"),
	})
	tblKey = tbl.key
	focusKey = tbl.key
	local bar = kit.el(root, "bar", "div", { class = "fp-bar fp-acts" })
	button(bar, "choose", "Use this folder", "check", { variant = "accent", busy = p.loading, disabled = p.err ~= nil, click = function(u)
		send(u, "pick", "choose")
	end })
	button(bar, "cancel", "Cancel", nil, { variant = "quiet", click = function(u)
		send(u, "pick", "cancel")
	end })
	kit.el(root, "hint", "p", { class = "fp-hint", text = if p.cwd == "~" then "Saves as blank: the login folder" else "Saves as " .. p.cwd })
end

local FILE_MENU = {
	{ id = "open", label = "Open", icon = "arrow-right" },
	{ id = "openlocal", label = "Edit local file", icon = "pen", keys = "⌘↓" },
	{ id = "download", label = "Download", icon = "download", keys = "⌃⌘D" },
	{ id = "upload", label = "Upload local copy", icon = "push", keys = "⌃⌘U" },
	{ id = "difflocal", label = "Compare with local", icon = "diff" },
	{ id = "rename", label = "Rename", icon = "pen", keys = "F2" },
	{ id = "copypath", label = "Copy path", icon = "copy", keys = "⇧⌘C" },
	{ id = "delete", label = "Delete", icon = "trash", destructive = true, keys = "⌘⌫" },
}

local BLANK_MENU = {
	{ id = "mkfile", label = "New file", icon = "file-plus", keys = "⌥⌘N" },
	{ id = "mkdir", label = "New folder", icon = "folder", keys = "⇧⌘N" },
	{ id = "uploadpick", label = "Upload files…", icon = "push" },
	{ id = "refresh", label = "Refresh", icon = "repeat", keys = "R" },
	{ id = "copycwd", label = "Copy folder path", icon = "copy" },
}

local filter = { cwd = nil, text = "", open = false }
local filterKey = nil

local promptField = nil
local navKey = nil

openPrompt = function(u, kind: string, name: string?)
	prompt = { kind = kind, name = name, value = name or "" }
	view.render(u, "", nil, draw)
	if promptField then
		u.focus(promptField)
	end
end

local function closePrompt(u)
	prompt = nil
	view.render(u, "", nil, draw)
	if focusKey then
		u.focus(focusKey)
	end
end

local function submitPrompt(u)
	local p = prompt
	if not p then
		return
	end
	if p.kind == "rename" then
		send(u, "browse", "rename", p.name .. "\t" .. p.value)
	else
		send(u, "browse", p.kind, p.value)
	end
	closePrompt(u)
end

local function drawPrompt(root)
	promptField = nil
	if not prompt then
		return
	end
	local p = prompt
	local dlg = kit.dialog(root, "prompt", {
		class = "fp-prompt",
		layer = "modal",
		anchor = { target = navKey or root.key, side = "below", gap = 8, margin = 12, dismiss = true },
	}, closePrompt)
	kit.el(dlg, "t", "h3", { class = "fp-prompt-t", text = if p.kind == "rename" then "Rename " .. p.name elseif p.kind == "mkfile" then "New file" else "New folder" })
	local well = kit.el(dlg, "w", "div", { class = "fld mono" })
	local f = kit.field(well, "in", {
		class = "fld-in",
		value = p.value,
		spellcheck = "false",
		placeholder = "Name",
		keys = { escape = "cancel" },
		on = {
			input = function(_u, ev)
				p.value = ev.value
			end,
			submit = function(u, ev)
				p.value = ev.value
				submitPrompt(u)
			end,
			shortcut = function(u)
				closePrompt(u)
			end,
		},
	})
	promptField = f.key
	local bar = kit.el(dlg, "bar", "div", { class = "fp-bar fp-prompt-bar" })
	button(bar, "ok", if p.kind == "rename" then "Rename" else "Create", "check", { variant = "accent", click = submitPrompt })
	button(bar, "cancel", "Cancel", nil, { variant = "quiet", click = closePrompt })
end

local function fileAction(u, names: { string }, act: string)
	if #names == 0 then
		return
	end
	if act == "delete" then
		local what = if #names == 1 then names[1] else #names .. " items"
		confirmDelete(u, "Delete " .. what .. " on the server?", "browse", "delete", names)
	elseif act == "rename" then
		if #names == 1 then
			openPrompt(u, "rename", names[1])
		end
	elseif act == "open" or act == "openlocal" or act == "difflocal" then
		if #names == 1 then
			send(u, "browse", act, names[1])
		end
	else
		send(u, "browse", act, table.concat(names, "\n"))
	end
end

local function drawBrowse(root)
	local c = M.conn
	local top = head(root, c.name)
	kit.button(top, "edit", {
		class = "btn sm quiet icon fp-gear",
		title = "Edit host",
		["aria-label"] = "Edit host",
		on = { click = function(u)
			send(u, "hosts", "edit", c.id)
		end },
	}, "gear")
	if c.loading then
		spinner(top, "spin")
	end
	local nav = kit.el(root, "nav", "div", { class = "fp-bar fp-nav" })
	navKey = nav.key
	button(nav, "hosts", "Hosts", "arrow-left", { variant = "quiet", click = function(u)
		send(u, "browse", "hosts")
	end })
	button(nav, "up", "Up", "arrow-up", { click = function(u)
		send(u, "browse", "up")
	end })
	button(nav, "refresh", "Refresh", "repeat", { busy = c.loading, click = function(u)
		send(u, "browse", "refresh")
	end })
	button(nav, "root", "Root", "folder", { variant = "quiet", click = function(u)
		send(u, "browse", "root")
	end })
	button(nav, "mkdir", nil, "folder-plus", { variant = "quiet", title = "New folder (⇧⌘N)", click = function(u)
		openPrompt(u, "mkdir", nil)
	end })
	button(nav, "uploadnew", nil, "push", { variant = "quiet", busy = c.picking, title = "Upload files from your Mac into this folder", click = function(u)
		send(u, "browse", "uploadpick")
	end })
	if c.ssh then
		button(nav, "ssh", nil, "terminal", { variant = "quiet", title = "Open an SSH session in this folder", click = function(u)
			send(u, "browse", "ssh")
		end })
	end
	button(nav, "filter", nil, "search", { variant = if filter.open then nil else "quiet", title = "Filter this folder (⌘F)", click = function(u)
		filter.open = not filter.open
		filter.text = ""
		view.render(u, "", nil, draw)
		if filter.open and filterKey then
			u.focus(filterKey)
		end
	end })
	local tblKey
	local addrIn = addressBar(nav, "browse", c.cwd, function()
		return tblKey
	end)
	if c.err then
		kit.el(root, "err", "div", { class = "fp-err", text = c.err })
	end
	if filter.cwd ~= c.cwd then
		filter.cwd, filter.text, filter.open = c.cwd, "", false
	end
	local function redrawAll(u)
		view.render(u, "", nil, draw)
	end
	local function closeFilter(u)
		filter.text, filter.open = "", false
		redrawAll(u)
		if tblKey then
			u.focus(tblKey)
		end
	end
	if filter.open then
		local fbar = kit.el(root, "filter", "div", { class = "fld fp-filter" })
		kit.glyph(fbar, "i", "search", "ico fp-filter-ico")
		local fin = kit.field(fbar, "in", {
			class = "fld-in",
			type = "text",
			value = filter.text,
			spellcheck = "false",
			placeholder = "Filter this folder",
			["aria-label"] = "Filter files",
			keys = { escape = "close", down = "list" },
			on = {
				input = function(u, ev)
					filter.text = ev.value
					redrawAll(u)
				end,
				submit = function(u)
					if tblKey then
						u.focus(tblKey)
					end
				end,
				shortcut = function(u, ev)
					if ev.value == "close" then
						closeFilter(u)
					elseif tblKey then
						u.focus(tblKey)
					end
				end,
			},
		})
		filterKey = fin.key
		kit.button(fbar, "x", {
			class = "btn sm quiet icon",
			title = "Clear filter (Esc)",
			["aria-label"] = "Clear filter",
			on = { click = closeFilter },
		}, "x")
	else
		filterKey = nil
	end
	local needle = string.lower(filter.text or "")
	local rows = {}
	for _, e in c.entries do
		if needle ~= "" and not string.find(string.lower(e.name), needle, 1, true) then
			continue
		end
		table.insert(rows, {
			id = e.name,
			icon = if e.kind == "dir" then "folder" elseif e.kind == "link" then "link" else "file",
			cells = { name = e.name, size = e.size, mtime = e.mtime },
			dir = e.kind == "dir",
			bytes = e.bytes or 0,
			ts = e.ts or 0,
		})
	end
	sortRows(rows, sorts.browse, function(r, col)
		if col == "size" then
			return r.bytes
		elseif col == "mtime" then
			return r.ts
		end
		return string.lower(r.id)
	end, function(r)
		return if r.dir then 0 else 1
	end)
	local s = sel.browse
	local function redraw(u)
		view.render(u, "", nil, draw)
	end
	local tbl = selTable(root, "files", "fp-table fp-files", s, {
		rows = rows,
		sort = sorts.browse,
		sortName = "browse",
		columns = {
			{ id = "name", head = "Name" },
			{ id = "size", head = "Size", align = "end", mono = true },
			{ id = "mtime", head = "Modified", mono = true },
		},
		empty = if c.loading then "" elseif needle ~= "" then "No matches" else "Empty folder",
		keys = { backspace = "up", r = "refresh", escape = "escape", ["cmd+backspace"] = "delete", ["cmd+delete"] = "delete", ["cmd+l"] = "address", ["ctrl+cmd+d"] = "download", ["ctrl+cmd+u"] = "upload", f2 = "rename", ["shift+f6"] = "rename", ["shift+cmd+n"] = "mkdir", ["alt+cmd+n"] = "mkfile", ["cmd+f"] = "filter", ["cmd+down"] = "openlocal", ["shift+cmd+c"] = "copypath" },
		onChange = redraw,
		onKey = function(u, act, names)
			if act == "escape" then
				if #names > 0 then
					s.set = {}
					redraw(u)
				elseif filter.open then
					closeFilter(u)
				else
					send(u, "browse", "hosts")
				end
			elseif act == "delete" or act == "download" or act == "upload" or act == "copypath" then
				fileAction(u, names, act)
			elseif act == "rename" then
				if s.cursor and s.set[s.cursor] then
					openPrompt(u, "rename", s.cursor)
				end
			elseif act == "mkdir" or act == "mkfile" then
				openPrompt(u, act, nil)
			elseif act == "openlocal" then
				fileAction(u, if s.cursor and s.set[s.cursor] then { s.cursor } else names, act)
			elseif act == "address" then
				u.focus(addrIn.key)
			elseif act == "filter" then
				filter.open = true
				redraw(u)
				if filterKey then
					u.focus(filterKey)
				end
			else
				send(u, "browse", act)
			end
		end,
		onActivate = function(u, id)
			send(u, "browse", "open", id)
		end,
		onMenu = function(u, names, ev, at)
			local menu = FILE_MENU
			if #names > 1 then
				menu = {}
				for _, m in FILE_MENU do
					if m.id ~= "open" and m.id ~= "openlocal" and m.id ~= "rename" and m.id ~= "difflocal" then
						table.insert(menu, m)
					end
				end
			end
			u.menu(at, menu, { x = ev.clientX, y = ev.clientY })
		end,
		onMenuPick = function(u, names, act)
			fileAction(u, names, act)
		end,
		blankMenu = BLANK_MENU,
		onBlankPick = function(u, act)
			if act == "mkdir" or act == "mkfile" then
				openPrompt(u, act, nil)
			else
				send(u, "browse", act)
			end
		end,
	})
	tblKey = tbl.key
	focusKey = tbl.key

	local names = selIds(s, rows)
	local none = #names == 0
	local acts = kit.el(root, "acts", "div", { class = "fp-bar fp-acts" })
	button(acts, "open", "Open", "arrow-right", { disabled = #names ~= 1, click = function(u)
		fileAction(u, names, "open")
	end })
	button(acts, "download", "Download", "download", { disabled = none, click = function(u)
		fileAction(u, names, "download")
	end })
	button(acts, "upload", "Upload local copy", "push", { disabled = none, title = "Send your local copy of the selection to the server, replacing it there (⌃⌘U)", click = function(u)
		fileAction(u, names, "upload")
	end })
	button(acts, "rename", "Rename", "pen", { variant = "quiet", disabled = #names ~= 1, title = "Rename (F2)", click = function(u)
		openPrompt(u, "rename", names[1])
	end })
	button(acts, "delete", "Delete", "trash", { variant = "quiet", disabled = none, click = function(u)
		fileAction(u, names, "delete")
	end })
	if #names > 1 then
		kit.el(acts, "count", "span", { class = "fp-count", text = plural(#names, "item", "items") .. " selected" })
	end

	local dock = kit.el(root, "dock", "footer", { class = "fp-dock" })
	local map = kit.el(dock, "map", "div", { class = "fp-map mono" })
	kit.el(map, "l", "span", { text = c.mapped or "No local folder" })
	kit.el(map, "a", "span", { class = "muted", text = "  ⇄  " })
	kit.el(map, "r", "span", { text = c.root })
	if c.auto then
		kit.el(map, "auto", "span", { class = "fp-tag", text = "Upload on save", title = "Change it in the host's settings (gear)" })
	end
	local need = if c.mapped then nil else "Set a local folder for this host first"
	local sync = kit.el(dock, "sync", "div", { class = "fp-bar fp-sync" })
	button(sync, "down", "Download all", "download", { busy = c.busyDown, disabled = need ~= nil, title = need, click = function(u)
		send(u, "browse", "sync", "down")
	end })
	button(sync, "up", "Upload all", "push", { busy = c.busyUp, disabled = need ~= nil, title = need, click = function(u)
		send(u, "browse", "sync", "up")
	end })
	button(sync, "compare", "Compare", "diff", { busy = c.busyCompare, disabled = need ~= nil, title = need, click = function(u)
		send(u, "browse", "compare")
		showLog = true
	end })
	statusLine(dock)
	if M.log ~= "" then
		button(dock, "logbtn", if showLog then "Hide log" else "Show log", nil, { variant = "quiet", click = function(u)
			showLog = not showLog
			view.render(u, "", nil, draw)
		end })
		if showLog then
			kit.el(dock, "log", "pre", { class = "fp-log mono", text = M.log, follow = true })
		end
	end
end

draw = function(root)
	focusKey = nil
	local pane = kit.el(root, "pane", "section", {
		class = "fp",
		on = { confirm = function(u, ev)
			local pc = pendingConfirm
			pendingConfirm = nil
			if pc and pc.scope == "ask" then
				send(u, "ask", if ev.value == "confirm" then "confirm" else "cancel", pc.id)
			elseif pc and ev.value == "confirm" then
				send(u, pc.scope, pc.act, pc.id)
			end
		end },
	})
	paneKey = pane.key
	local screen = M.screen
	if screen == "edit" and M.edit then
		drawEdit(pane)
	elseif screen == "pick" and M.pick then
		drawPick(pane)
	elseif screen == "browse" and M.conn then
		drawBrowse(pane)
		drawPrompt(pane)
	else
		drawHosts(pane)
	end
end

local function render(u)
	syncDrafts()
	takeCompletion()
	if not sortsLoaded and M.sorts then
		sortsLoaded = true
		for k, v in M.sorts do
			if sorts[k] and type(v) == "table" and v.col then
				sorts[k] = { col = v.col, dir = if v.dir == "desc" then "desc" else "asc" }
			end
		end
	end
	local screen = M.screen
	local cwd = if M.conn then M.conn.cwd else nil
	if screen == "browse" and (screen ~= lastScreen or cwd ~= lastCwd) then
		sel.browse = newSel()
	end
	lastCwd = cwd
	if screen ~= lastScreen then
		if screen == "pick" then
			sel.pick = nil
		end
	end
	view.render(u, "", nil, draw)
	local editRev = if M.edit then M.edit.rev else nil
	if (screen ~= lastScreen or editRev ~= lastEditRev) and focusKey then
		u.focus(focusKey)
	end
	lastScreen = screen
	lastEditRev = editRev
	local a = M.ask
	if a and a.rev ~= lastAskRev and paneKey then
		lastAskRev = a.rev
		pendingConfirm = { scope = "ask", id = tostring(a.rev) }
		u.confirm(paneKey, { title = a.title, message = a.message, confirm = a.confirm, destructive = true })
	end
end

return {
	mount = function(u, model)
		M = model
		render(u)
	end,
	update = function(u, model)
		M = model
		render(u)
	end,
	event = function(u, ev)
		view.event(u, ev)
	end,
	unmount = function()
		view.reset()
	end,
}
