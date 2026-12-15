-- entity_census: Analyse von Items und Mobs auf dem Server
--
-- /census [all|items|mobs|other] [anzahl] [datei]
--     Zählt alle aktiven Entities nach Typ und nach Mapblock (16x16x16).
-- /census_time [sekunden] [anzahl] [datei]
--     Misst für die angegebene Zeit, wie viel on_step-Zeit jeder Entity-Typ
--     und jeder Mapblock kostet. Ohne laufende Messung kostet der Mod nichts.
--
--     Ergebnisse kommen in den Chat. Mit dem Zusatz "datei" wird außerdem ein
--     vollständiger Bericht in den Weltordner geschrieben (sonst nie).
-- /census_tp <nr>
--     Teleportiert zum Hotspot <nr> aus deinem letzten Bericht.
-- /census_clear <all|radius> [itemname]   dann   /census_clear ok
--     Entfernt herumliegende Items (__builtin:item), optional nur eine Sorte.
--     all:    nur in gerade aktiven Gebieten, sofort.
--     radius: auch in inaktiven Mapblocks. Die Blocks werden dafür nacheinander
--             kurz aktiviert, durchsucht und wieder freigegeben.
--     Erst Vorschau, dann Bestätigung. /census_clear stop bricht ab.
--
-- Gezählt werden nur aktive Objekte (in geladenen, aktiven Mapblocks).

local PRIV = "server"
local CHAT_LINES = 5          -- Einträge pro Abschnitt im Chat
local DEFAULT_TOP = 25        -- Einträge pro Abschnitt in der Datei
local DEFAULT_SECONDS = 30
local MAX_SECONDS = 300

local get_us_time = core.get_us_time
local floor = math.floor

local last_hotspots = {}      -- Spielername -> Liste von Positionen
local timing = nil            -- laufende Messung oder nil

---------------------------------------------------------------------------
-- Hilfsfunktionen
---------------------------------------------------------------------------

local function add(t, k, n)
	t[k] = (t[k] or 0) + (n or 1)
end

local function block_of(pos)
	local bx, by, bz = floor(pos.x / 16), floor(pos.y / 16), floor(pos.z / 16)
	return bx .. "," .. by .. "," .. bz, vector.new(bx * 16 + 8, by * 16 + 8, bz * 16 + 8)
end

local function sorted(tbl, value_of)
	local arr = {}
	for k, v in pairs(tbl) do
		arr[#arr + 1] = { key = k, value = v }
	end
	table.sort(arr, function(a, b) return value_of(a.value) > value_of(b.value) end)
	return arr
end

local function classify(ent)
	if ent.name == "__builtin:item" then
		return "item"
	elseif ent.is_mob then        -- von mcl_mobs gesetzt
		return "mob"
	end
	return "other"
end

local function type_name(ent, class)
	if class == "item" then
		local stack = ItemStack(ent.itemstring or "")
		return "item: " .. (stack:is_empty() and "?" or stack:get_name()), stack:get_count()
	end
	return ent.name or "?", 1
end

local function fmt_pos(p)
	return ("(%d,%d,%d)"):format(p.x, p.y, p.z)
end

local function owners_at(pos)
	if not (core.global_exists("areas") and areas.getAreasAtPos) then
		return nil
	end
	local names, seen = {}, {}
	for _, area in pairs(areas:getAreasAtPos(pos)) do
		if area.owner and not seen[area.owner] then
			seen[area.owner] = true
			names[#names + 1] = area.owner
		end
	end
	return #names > 0 and table.concat(names, ", ") or nil
end

local function nearest_player(pos)
	local best, best_d
	for _, player in ipairs(core.get_connected_players()) do
		local d = vector.distance(player:get_pos(), pos)
		if not best_d or d < best_d then
			best, best_d = player:get_player_name(), d
		end
	end
	return best and ("%s (%d m)"):format(best, best_d) or "-"
end

-- "a 12, b 5, c 1" aus einer Tabelle name -> zahl
local function breakdown(tbl, n, fmt)
	fmt = fmt or "%s %d"
	local parts = {}
	for i, e in ipairs(sorted(tbl, function(v) return v end)) do
		if i > n then
			parts[#parts + 1] = "…"
			break
		end
		parts[#parts + 1] = fmt:format(e.key, e.value)
	end
	return table.concat(parts, ", ")
end

local function hotspot_line(i, pos, main, types, fmt)
	local line = ("#%-3d %-16s %s  [%s]"):format(i, fmt_pos(pos), main, breakdown(types, 3, fmt))
	local owners = owners_at(pos)
	if owners then
		line = line .. "  Besitzer: " .. owners
	end
	return line .. "  nächster Spieler: " .. nearest_player(pos)
end

local report_seq = 0

-- Optionen aus den Befehlsparametern: Zusatz "datei" (oder "file") und bis zu
-- zwei Wörter/Zahlen davor. Liefert die übrigen Wörter und ob eine Datei gewünscht ist.
local function split_params(param)
	local words, to_file = {}, false
	for w in param:gmatch("%S+") do
		if w == "datei" or w == "file" then
			to_file = true
		else
			words[#words + 1] = w
		end
	end
	return words, to_file
end

-- Wie viele Einträge pro Abschnitt: im Chat und (falls gewünscht) in der Datei
local function make_opts(anzahl, to_file)
	local n = tonumber(anzahl)
	return {
		to_file = to_file,
		chat_n = to_file and CHAT_LINES or (n or CHAT_LINES),
		file_n = n or DEFAULT_TOP,
	}
end

local function opts_max(opts)
	return opts.to_file and math.max(opts.chat_n, opts.file_n) or opts.chat_n
end

local function deliver(name, kind, title, lines, chat_sections, opts)
	local file, ok
	if opts.to_file then
		report_seq = report_seq + 1
		file = ("%s/entity_census_%s_%s_%d.txt"):format(core.get_worldpath(),
			os.date("%Y%m%d-%H%M%S"), kind, report_seq)
		ok = core.safe_file_write(file, title .. "\n\n" .. table.concat(lines, "\n") .. "\n")
		core.log("action", ("[entity_census] %s -> %s"):format(title, ok and file or "Schreibfehler"))
	end

	if core.get_player_by_name(name) then
		core.chat_send_player(name, core.colorize("#ffaa00", title))
		for _, line in ipairs(chat_sections) do
			core.chat_send_player(name, line)
		end
		if opts.to_file then
			core.chat_send_player(name, ok and ("Vollständiger Bericht: " .. file)
				or "Bericht konnte nicht geschrieben werden!")
		end
	elseif not opts.to_file then
		-- Aufruf von außerhalb des Spiels (z. B. Konsole) und keine Datei: ins Server-Log
		core.log("action", "[entity_census] " .. title .. "\n" .. table.concat(chat_sections, "\n"))
	end
end

---------------------------------------------------------------------------
-- Zählung
---------------------------------------------------------------------------

local function take_census(filter)
	local r = {
		total = 0, classes = {}, types = {}, amounts = {}, blocks = {},
		tamed = 0, named = 0, block_count = 0,
	}
	for _, ent in pairs(core.luaentities) do
		local pos = ent.object and ent.object:get_pos()
		if pos then
			local class = classify(ent)
			if filter == "all" or filter == class then
				local tname, amount = type_name(ent, class)
				r.total = r.total + 1
				add(r.classes, class)
				add(r.types, tname)
				add(r.amounts, tname, amount)
				if class == "mob" then
					if ent.tamed then r.tamed = r.tamed + 1 end
					if ent.nametag and ent.nametag ~= "" then r.named = r.named + 1 end
				end

				local key, center = block_of(pos)
				local b = r.blocks[key]
				if not b then
					b = { pos = center, count = 0, types = {} }
					r.blocks[key] = b
					r.block_count = r.block_count + 1
				end
				b.count = b.count + 1
				add(b.types, tname)
			end
		end
	end
	return r
end

local function census_report(name, filter, opts)
	local r = take_census(filter)
	local top_n = opts_max(opts)
	local lines, chat = {}, {}
	local function both(line, in_chat)
		lines[#lines + 1] = line
		if in_chat then chat[#chat + 1] = line end
	end

	both(("Gesamt: %d Entities (Items: %d, Mobs: %d, Sonstige: %d) in %d Mapblocks; Mobs gezähmt: %d, mit Namen: %d")
		:format(r.total, r.classes.item or 0, r.classes.mob or 0, r.classes.other or 0,
			r.block_count, r.tamed, r.named), true)

	both("", false)
	both("-- Häufigste Typen --", true)
	for i, e in ipairs(sorted(r.types, function(v) return v end)) do
		if i > top_n then break end
		local extra = ""
		if e.key:sub(1, 6) == "item: " then
			extra = (" (%d Stück)"):format(r.amounts[e.key])
		end
		both(("%3d. %-40s %5d%s"):format(i, e.key, e.value, extra), i <= opts.chat_n)
	end

	both("", false)
	both("-- Hotspots (Mapblocks nach Anzahl Entities) --", true)
	local spots = {}
	for i, e in ipairs(sorted(r.blocks, function(b) return b.count end)) do
		if i > top_n then break end
		spots[i] = e.value.pos
		both(hotspot_line(i, e.value.pos, ("%4d Entities"):format(e.value.count), e.value.types),
			i <= opts.chat_n)
	end
	last_hotspots[name] = spots
	chat[#chat + 1] = "Mit /census_tp <nr> zu einem Hotspot springen."

	deliver(name, filter, ("Entity-Zählung (%s), %s"):format(filter, os.date("%Y-%m-%d %H:%M:%S")),
		lines, chat, opts)
end

---------------------------------------------------------------------------
-- Zeitmessung (on_step)
---------------------------------------------------------------------------

local function stop_timing()
	local t = timing
	if not t then return end
	timing = nil

	for ename, orig in pairs(t.originals) do
		core.registered_entities[ename].on_step = orig
	end

	local seconds = (get_us_time() - t.start) / 1e6
	local steps = math.max(t.steps, 1)
	local total_us = 0
	for _, v in pairs(t.types) do total_us = total_us + v.us end

	local lines, chat = {}, {}
	local function both(line, in_chat)
		lines[#lines + 1] = line
		if in_chat then chat[#chat + 1] = line end
	end

	both(("Messdauer %.1f s, %d Server-Steps. Entity-on_step gesamt: %.1f ms pro Step im Schnitt")
		:format(seconds, t.steps, total_us / steps / 1000), true)

	both("", false)
	both("-- Teuerste Entity-Typen (Ø pro Step | Aufrufe | Ø pro Aufruf) --", true)
	local top_n = opts_max(t.opts)
	for i, e in ipairs(sorted(t.types, function(v) return v.us end)) do
		if i > top_n then break end
		local v = e.value
		both(("%3d. %-40s %8.2f ms  %7d  %6d µs"):format(i, e.key, v.us / steps / 1000,
			v.calls, floor(v.us / v.calls)), i <= t.opts.chat_n)
	end

	both("", false)
	both("-- Teuerste Mapblocks (Ø ms pro Step) --", true)
	local spots = {}
	for i, e in ipairs(sorted(t.blocks, function(b) return b.us end)) do
		if i > top_n then break end
		spots[i] = e.value.pos
		local per_type_ms = {}
		for k, us in pairs(e.value.types) do
			per_type_ms[k] = us / steps / 1000
		end
		both(hotspot_line(i, e.value.pos, ("%7.2f ms"):format(e.value.us / steps / 1000),
			per_type_ms, "%s %.2f ms"), i <= t.opts.chat_n)
	end
	last_hotspots[t.caller] = spots
	chat[#chat + 1] = "Mit /census_tp <nr> zu einem Hotspot springen."

	deliver(t.caller, "zeit", ("Entity-Zeitmessung, %s"):format(os.date("%Y-%m-%d %H:%M:%S")),
		lines, chat, t.opts)
end

local function start_timing(caller, seconds, opts)
	timing = {
		caller = caller, opts = opts, start = get_us_time(), steps = 0,
		originals = {}, types = {}, blocks = {},
	}
	local t = timing

	for ename, def in pairs(core.registered_entities) do
		local orig = def.on_step
		if type(orig) == "function" then
			t.originals[ename] = orig
			def.on_step = function(self, ...)
				local pos = self.object:get_pos()
				local t0 = get_us_time()
				orig(self, ...)
				local us = get_us_time() - t0
				if timing ~= t or not pos then return end

				local tname = ename
				if ename == "__builtin:item" then
					tname = type_name(self, "item")
				end
				local ty = t.types[tname]
				if not ty then
					ty = { us = 0, calls = 0 }
					t.types[tname] = ty
				end
				ty.us = ty.us + us
				ty.calls = ty.calls + 1

				local key, center = block_of(pos)
				local b = t.blocks[key]
				if not b then
					b = { pos = center, us = 0, types = {} }
					t.blocks[key] = b
				end
				b.us = b.us + us
				add(b.types, tname, us)
			end
		end
	end

	core.after(seconds, function()
		if timing == t then stop_timing() end
	end)
end

core.register_globalstep(function()
	if timing then
		timing.steps = timing.steps + 1
	end
end)

core.register_on_shutdown(function()
	timing = nil
end)

---------------------------------------------------------------------------
-- Chatbefehle
---------------------------------------------------------------------------

local FILTERS = { all = "all", items = "item", mobs = "mob", other = "other" }

core.register_chatcommand("census", {
	params = "[all|items|mobs|other] [anzahl] [datei]",
	description = "Aktive Entities nach Typ und Mapblock zählen (\"datei\": Bericht in den Weltordner)",
	privs = { [PRIV] = true },
	func = function(name, param)
		local words, to_file = split_params(param)
		local f, n = words[1], words[2]
		if f and tonumber(f) then      -- nur eine Zahl angegeben: /census 10
			f, n = nil, f
		end
		local filter = FILTERS[f or "all"]
		if not filter or (n and not tonumber(n)) or #words > 2 then
			return false, "Benutzung: /census [all|items|mobs|other] [anzahl] [datei]"
		end
		census_report(name, filter, make_opts(n, to_file))
		return true
	end,
})

core.register_chatcommand("census_time", {
	params = "[sekunden] [anzahl] [datei] | stop",
	description = "on_step-Zeit pro Entity-Typ und Mapblock messen (\"datei\": Bericht in den Weltordner)",
	privs = { [PRIV] = true },
	func = function(name, param)
		if param:match("^%s*stop%s*$") then
			if not timing then
				return false, "Es läuft keine Messung."
			end
			stop_timing()
			return true
		end
		if timing then
			return false, "Es läuft bereits eine Messung (gestartet von " .. timing.caller .. ")."
		end
		local words, to_file = split_params(param)
		local s, n = words[1], words[2]
		if (s and not tonumber(s)) or (n and not tonumber(n)) or #words > 2 then
			return false, "Benutzung: /census_time [sekunden] [anzahl] [datei] | stop"
		end
		local seconds = math.min(tonumber(s) or DEFAULT_SECONDS, MAX_SECONDS)
		if seconds < 1 then
			return false, "Mindestens 1 Sekunde."
		end
		start_timing(name, seconds, make_opts(n, to_file))
		return true, ("Messung läuft %d s. Ergebnis kommt automatisch (vorzeitig: /census_time stop)."):format(seconds)
	end,
})

core.register_chatcommand("census_tp", {
	params = "<nr>",
	description = "Zu einem Hotspot aus dem letzten Bericht teleportieren",
	privs = { [PRIV] = true },
	func = function(name, param)
		local player = core.get_player_by_name(name)
		if not player then
			return false, "Nur im Spiel möglich."
		end
		local spots = last_hotspots[name]
		local pos = spots and spots[tonumber(param) or 0]
		if not pos then
			return false, "Kein solcher Hotspot. Zuerst /census oder /census_time ausführen."
		end
		player:set_pos(pos)
		return true, "Teleportiert nach " .. fmt_pos(pos)
	end,
})

---------------------------------------------------------------------------
-- Herumliegende Items entfernen
---------------------------------------------------------------------------

local CONFIRM_SECONDS = 60
local MAX_RADIUS  = tonumber(core.settings:get("entity_census.max_clear_radius")) or 960
local BATCH_SIZE  = tonumber(core.settings:get("entity_census.clear_batch_size")) or 48
local WAIT_STEP   = 0.25      -- s zwischen Prüfungen, ob ein Stapel aktiv ist
local WAIT_MAX    = 8         -- s, danach wird der Stapel trotzdem durchsucht
local CHECKS_PER_STEP = 1000  -- höchstens so viele Mapblocks pro Server-Step prüfen
local REPORT_EVERY    = 10    -- Fortschrittsmeldung alle x Prozent

local pending_clear = {}      -- Spielername -> Auswahl, die auf Bestätigung wartet
local clear_job = nil         -- laufender Radius-Löschauftrag oder nil

local iterate_area = core.objects_in_area or function(minp, maxp)
	local list, i = core.get_objects_in_area(minp, maxp), 0
	return function()
		repeat
			i = i + 1
		until not list[i] or list[i]:get_pos()
		return list[i]
	end
end

local function describe(sel)
	local where = sel.center and ("im Umkreis von %d Nodes um %s"):format(sel.radius, fmt_pos(sel.center))
		or "in allen aktiven Gebieten"
	return (sel.item and ("Items vom Typ %s "):format(sel.item) or "Items ") .. where
end

-- Prüft ein Objekt gegen die Auswahl. Liefert die Stückzahl und Sorte, wenn es passt.
local function matches(sel, obj)
	local ent = obj:get_luaentity()
	if not ent or ent.name ~= "__builtin:item" then
		return nil
	end
	local pos = obj:get_pos()
	if not pos or (sel.center and vector.distance(pos, sel.center) > sel.radius) then
		return nil
	end
	local stack = ItemStack(ent.itemstring or "")
	local iname = stack:is_empty() and "?" or stack:get_name()
	if sel.item and iname ~= sel.item then
		return nil
	end
	return stack:get_count(), iname
end

-- Aktive Items, die zur Auswahl passen
local function select_active_items(sel)
	local objects, stueck, by_type = {}, 0, {}
	for _, ent in pairs(core.luaentities) do
		local obj = ent.object
		local count, iname
		if obj then
			count, iname = matches(sel, obj)
		end
		if count then
			objects[#objects + 1] = obj
			stueck = stueck + count
			add(by_type, iname, count)
		end
	end
	return objects, stueck, by_type
end

-- Läuft nach und nach durch alle Mapblocks, die die Kugel um center schneiden.
-- Bei großen Radien wären das Hunderttausende, darum keine fertige Liste.
local function block_cursor(center, radius)
	local b1 = vector.apply(vector.divide(vector.subtract(center, radius), 16), floor)
	local b2 = vector.apply(vector.divide(vector.add(center, radius), 16), floor)
	local nx, ny, nz = b2.x - b1.x + 1, b2.y - b1.y + 1, b2.z - b1.z + 1
	local c = { total = nx * ny * nz, done = 0 }
	local r2 = radius * radius
	-- liefert die Minimalposition des nächsten Blocks in der Kugel oder nil
	function c.next()
		while c.done < c.total do
			local i = c.done
			c.done = c.done + 1
			local x = b1.x + i % nx
			local y = b1.y + floor(i / nx) % ny
			local z = b1.z + floor(i / (nx * ny))
			local mx, my, mz = x * 16, y * 16, z * 16
			local dx = math.max(mx, math.min(center.x, mx + 15)) - center.x
			local dy = math.max(my, math.min(center.y, my + 15)) - center.y
			local dz = math.max(mz, math.min(center.z, mz + 15)) - center.z
			if dx * dx + dy * dy + dz * dz <= r2 then
				return vector.new(mx, my, mz)
			end
		end
	end
	return c
end

-- Ungefähre Anzahl Mapblocks in der Kugel (für die Vorschau)
local function approx_blocks(radius)
	return floor(4 / 3 * math.pi * ((radius + 8) / 16) ^ 3 + 0.5)
end

local function notify(name, text)
	if core.get_player_by_name(name) then
		core.chat_send_player(name, "[census_clear] " .. text)
	end
end

local function finish_job(j, aborted)
	if clear_job == j then
		clear_job = nil
	end
	for _, minp in ipairs(j.batch) do
		core.forceload_free_block(minp, true)
	end
	j.batch = {}
	local secs = (get_us_time() - j.start) / 1e6
	local summary = ("%d Item-Entities (%d Stück) entfernt, %d Mapblocks durchsucht, %d nicht vorhanden, %.0f s")
		:format(j.removed, j.stueck, j.scanned, j.missing, secs)
	core.log("action", ("[entity_census] %s: %s%s, %s: %s"):format(j.caller,
		aborted and "ABGEBROCHEN, bis dahin " or "", summary, describe(j.sel), breakdown(j.by_type, 1000)))
	notify(j.caller, (aborted and "Abgebrochen. Bis dahin " or "Fertig: ") .. summary .. ".")
end

local function scan_block(j, minp)
	for obj in iterate_area(minp, vector.add(minp, 15)) do
		local count, iname = matches(j.sel, obj)
		if count then
			obj:remove()
			j.removed = j.removed + 1
			j.stueck = j.stueck + count
			add(j.by_type, iname, count)
		end
	end
	j.scanned = j.scanned + 1
end

local next_batch -- vorwärts deklariert

local function wait_for_batch(j, waited)
	if clear_job ~= j then return end
	local ready = true
	for _, minp in ipairs(j.batch) do
		if not core.compare_block_status(minp, "active") then
			ready = false
			break
		end
	end
	if not ready and waited < WAIT_MAX then
		core.after(WAIT_STEP, wait_for_batch, j, waited + WAIT_STEP)
		return
	end
	for _, minp in ipairs(j.batch) do
		scan_block(j, minp)
		core.forceload_free_block(minp, true)
	end
	j.batch = {}
	core.after(0, next_batch, j)
end

next_batch = function(j)
	if clear_job ~= j then return end
	local checks = 0
	while #j.batch < BATCH_SIZE and checks < CHECKS_PER_STEP do
		local minp = j.cursor.next()
		if not minp then break end
		checks = checks + 1
		if core.compare_block_status(minp, "active") then
			scan_block(j, minp)           -- schon aktiv: sofort durchsuchen
		else
			core.load_area(minp)          -- lädt von der Platte, generiert aber nichts
			-- Für nie generierte Blocks legt load_area nur einen Platzhalter voller
			-- "ignore" an. Den dürfen wir nicht forceloaden, sonst wird dort Terrain generiert.
			if core.get_node(minp).name == "ignore" then
				j.missing = j.missing + 1 -- nie generiert, dort kann nichts liegen
			else
				core.forceload_block(minp, true, -1)
				j.batch[#j.batch + 1] = minp
			end
		end
	end

	local percent = floor(j.cursor.done / j.cursor.total * 100)
	if percent >= j.next_report and percent < 100 then
		notify(j.caller, ("%d %%, bisher %d Items entfernt …"):format(percent, j.removed))
		j.next_report = (floor(percent / REPORT_EVERY) + 1) * REPORT_EVERY
	end

	if #j.batch == 0 then
		if j.cursor.done >= j.cursor.total then
			finish_job(j, false)
		else
			core.after(0, next_batch, j) -- Prüf-Limit erreicht, im nächsten Step weiter
		end
		return
	end
	core.after(WAIT_STEP, wait_for_batch, j, WAIT_STEP)
end

local function start_job(caller, sel)
	clear_job = {
		caller = caller, sel = sel, start = get_us_time(),
		cursor = block_cursor(sel.center, sel.radius), batch = {},
		removed = 0, stueck = 0, by_type = {}, scanned = 0, missing = 0, next_report = REPORT_EVERY,
	}
	next_batch(clear_job)
end

core.register_on_shutdown(function()
	clear_job = nil -- vorübergehende Forceloads werden ohnehin nicht gespeichert
end)

core.register_chatcommand("census_clear", {
	params = "<all|radius> [itemname] | ok | stop",
	description = "Herumliegende Items entfernen (erst Vorschau, dann /census_clear ok)",
	privs = { [PRIV] = true },
	func = function(name, param)
		param = param:match("^%s*(.-)%s*$")

		if param == "stop" then
			if not clear_job then
				return false, "Es läuft kein Löschauftrag."
			end
			finish_job(clear_job, true)
			return true
		end

		-- Schritt 2: Bestätigung
		if param == "ok" then
			local sel = pending_clear[name]
			pending_clear[name] = nil
			if not sel or os.time() > sel.expires then
				return false, "Nichts zu bestätigen (oder Vorschau älter als "
					.. CONFIRM_SECONDS .. " s). Zuerst /census_clear <all|radius> ausführen."
			end
			if sel.center then
				if clear_job then
					return false, "Es läuft bereits ein Löschauftrag von " .. clear_job.caller .. "."
				end
				start_job(name, sel)
				return true, "Gestartet. Fortschritt kommt im Chat, abbrechen mit /census_clear stop."
			end
			-- "all": neu auswählen, seit der Vorschau kann sich etwas geändert haben
			local objects, stueck, by_type = select_active_items(sel)
			for _, obj in ipairs(objects) do
				obj:remove()
			end
			core.log("action", ("[entity_census] %s hat %d Item-Entities (%d Stück) entfernt, %s: %s")
				:format(name, #objects, stueck, describe(sel), breakdown(by_type, 1000)))
			return true, ("%d Item-Entities (%d Stück) entfernt."):format(#objects, stueck)
		end

		-- Schritt 1: Auswahl und Vorschau
		local scope, item = param:match("^(%S+)%s*(%S*)$")
		if not scope then
			return false, "Benutzung: /census_clear <all|radius> [itemname], danach /census_clear ok"
		end
		local sel = { item = item ~= "" and item or nil }
		if sel.item and not core.registered_items[sel.item] then
			return false, "Unbekanntes Item: " .. sel.item .. " (vollständigen Namen angeben, z. B. mcl_core:dirt)"
		end

		if scope == "all" then
			local objects, stueck, by_type = select_active_items(sel)
			if #objects == 0 then
				return true, "Keine " .. describe(sel) .. " gefunden."
			end
			sel.expires = os.time() + CONFIRM_SECONDS
			pending_clear[name] = sel
			return true, ("Vorschau, %s: %d Item-Entities (%d Stück) würden entfernt [%s].\nBestätigen mit /census_clear ok (innerhalb %d s).")
				:format(describe(sel), #objects, stueck, breakdown(by_type, 5), CONFIRM_SECONDS)
		end

		local radius = tonumber(scope)
		if not radius or radius <= 0 then
			return false, "Erstes Argument muss 'all' oder ein Radius (Zahl) sein."
		end
		if radius > MAX_RADIUS then
			return false, ("Radius höchstens %d (Einstellung entity_census.max_clear_radius)."):format(MAX_RADIUS)
		end
		local player = core.get_player_by_name(name)
		if not player then
			return false, "Ein Radius geht nur im Spiel. Von außen: /census_clear all"
		end
		sel.center = vector.round(player:get_pos())
		sel.radius = radius
		sel.expires = os.time() + CONFIRM_SECONDS
		pending_clear[name] = sel

		local blocks = approx_blocks(radius)
		local _, active_stueck = select_active_items(sel)
		return true, ("Vorschau, %s: bis zu ~%d Mapblocks. Nur bereits generierte werden geladen und durchsucht, "
			.. "in Stapeln zu %d, etwa 2 s pro Stapel (höchstens ~%d min, wenn alle generiert sind). "
			.. "Schon aktiv sichtbar: %d Stück.\nBestätigen mit /census_clear ok (innerhalb %d s).")
			:format(describe(sel), blocks, BATCH_SIZE, math.ceil(blocks / BATCH_SIZE * 2 / 60),
				active_stueck, CONFIRM_SECONDS)
	end,
})
