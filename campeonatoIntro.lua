-- ============================================================================
--  MGE · Intro de campeonato (estilo F1)
--
--  Se activa SOLO si la fecha está marcada como "campeonato" (botón/panel de admin).
--  Arranca sola al pasar de la clasificación a la carrera, en el minuto de espera
--  anterior a la vuelta previa, y tiene tres partes:
--    1) Sobrevuelo aéreo del circuito, con el sentido de carrera marcado y un título editable
--    2) Grilla de partida: 2 autos por fila con nombre, marca/auto y tiempo de clasificación
--    3) Tabla de posiciones del campeonato (se edita y se guarda desde el panel de admin)
--
--  Extra Options (todo opcional, sirve de valor inicial):
--    [CHAMPIONSHIP]
--    ACTIVE = 0                      ; 1 = es fecha de campeonato
--    TITLE = "CAMPEONATO MGE - FECHA 1 - CIRCUITO"
--    STANDINGS = "Piloto Uno=25;Piloto Dos=18"
--    INTRO_START_SECONDS = 50        ; cuántos segundos antes de la largada arranca la intro
--    ADMIN_ONLY = 1
-- ============================================================================

sim = ac.getSim()
car = ac.getCar(0)

local TAG = "[CHAMP] "
local function log(s) ac.log(TAG .. tostring(s)) end

-- ===== Datos guardados en cada PC (sobreviven a reconexiones) =====
local store = ac.storage({
    title = "CAMPEONATO MGE - FECHA 1 - CIRCUITO",
    active = 0,
    standings = "",
}, "mgeChampIntro")

local introStartSeconds = 50
local adminFlag = ui.OnlineExtraFlags.Admin
local armedAdmin = false        -- true si ESTE cliente mandó datos (reenvía antes de la carrera)
local resentThisRace = false

-- ===== Utilidades =====
local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local function clipBytes(s, n)
    s = tostring(s or "")
    if #s <= n then return s end
    return s:sub(1, n)
end

local function formatTime(ms)
    if not ms or ms <= 0 then return "--:--.---" end
    local total = math.floor(ms + 0.5)
    local m = math.floor(total / 60000)
    local s = math.floor((total % 60000) / 1000)
    local r = total % 1000
    return string.format("%d:%02d.%03d", m, s, r)
end

local function easeInOut(t)
    if t <= 0 then return 0 elseif t >= 1 then return 1 end
    return t * t * (3 - 2 * t)
end

local function clamp01(x) if x < 0 then return 0 elseif x > 1 then return 1 end return x end

-- Tabla de campeonato: texto "Nombre, puntos" (una por línea) <-> lista ordenada
local function parseStandings(text)
    local rows = {}
    for line in (tostring(text or "") .. "\n"):gmatch("(.-)\r?\n") do
        line = trim(line)
        if line ~= "" then
            local name, pts = line:match("^(.-)%s*[,;:=]%s*(%-?%d+)%s*$")
            if name and trim(name) ~= "" then
                rows[#rows + 1] = { name = trim(name), pts = tonumber(pts) or 0 }
            else
                rows[#rows + 1] = { name = line, pts = 0 }
            end
        end
    end
    -- orden estable por puntos (mayor a menor)
    for i, r in ipairs(rows) do r.order = i end
    table.sort(rows, function(a, b)
        if a.pts ~= b.pts then return a.pts > b.pts end
        return a.order < b.order
    end)
    return rows
end

local function normalizeStandings(text)
    local rows = parseStandings(text)
    local out = {}
    for _, r in ipairs(rows) do out[#out + 1] = r.name .. ", " .. tostring(r.pts) end
    return table.concat(out, "\n")
end

local function notify(title, msg)
    local ok = pcall(function() ac.setSystemMessage(title, msg) end)
    if not ok then log(title .. " - " .. msg) end
end

-- ===== Sincronización entre clientes =====
local qualiTimes = {}       -- [nombre] = mejor tiempo de clasificación (ms)
local introCancelled = false

local champConfigEvent = ac.OnlineEvent({
    key = ac.StructItem.key("MGE Champ Config"),
    active = ac.StructItem.boolean(),
    title = ac.StructItem.string(96),
}, function(sender, message)
    store.active = message.active and 1 or 0
    store.title = tostring(message.title or "")
    log("Config recibida de " .. sender:driverName() .. ": active=" .. tostring(message.active) .. " title='" .. tostring(message.title) .. "'")
end, ac.SharedNamespace.ServerScript)

local stBuf = { rev = -1, parts = {}, total = 0, got = 0 }
local champStandingsEvent = ac.OnlineEvent({
    key = ac.StructItem.key("MGE Champ Standings"),
    rev = ac.StructItem.float(),
    idx = ac.StructItem.float(),
    total = ac.StructItem.float(),
    data = ac.StructItem.string(110),
}, function(sender, m)
    if stBuf.rev ~= m.rev then
        stBuf = { rev = m.rev, parts = {}, total = m.total, got = 0 }
    end
    if not stBuf.parts[m.idx] then
        stBuf.parts[m.idx] = tostring(m.data or "")
        stBuf.got = stBuf.got + 1
    end
    if stBuf.total > 0 and stBuf.got >= stBuf.total and not stBuf.done then
        stBuf.done = true
        local t = {}
        for i = 1, stBuf.total do t[#t + 1] = stBuf.parts[i] or "" end
        local joined = table.concat(t):gsub("|", "\n")
        store.standings = joined
        log("Tabla de campeonato recibida de " .. sender:driverName() .. " (" .. #parseStandings(joined) .. " pilotos)")
    end
end, ac.SharedNamespace.ServerScript)

local qualiTimeEvent = ac.OnlineEvent({
    key = ac.StructItem.key("MGE Quali Time"),
    timeMs = ac.StructItem.float(),
}, function(sender, message)
    local name = sender:driverName()
    if message.timeMs > 0 and (not qualiTimes[name] or message.timeMs < qualiTimes[name]) then
        qualiTimes[name] = message.timeMs
    end
end, ac.SharedNamespace.ServerScript)

local introCancelEvent = ac.OnlineEvent({
    key = ac.StructItem.key("MGE Intro Cancel"),
    cancel = ac.StructItem.boolean(),
}, function(sender, message)
    introCancelled = message.cancel
    log("Intro " .. (message.cancel and "cancelada" or "rehabilitada") .. " por " .. sender:driverName())
end, ac.SharedNamespace.ServerScript)

-- Cola de envíos espaciados (varios eventos en el mismo cuadro pueden perderse)
local sendQueue = {}
local function queueSend(delay, fn) sendQueue[#sendQueue + 1] = { t = delay, fn = fn } end

local function broadcastChampionship()
    armedAdmin = true
    sendQueue = {}          -- descarta envíos viejos pendientes: solo vale el dato más reciente
    local title = clipBytes(trim(store.title), 90)
    local active = store.active == 1
    local text = normalizeStandings(store.standings)
    store.standings = text
    local packed = text:gsub("\n", "|")
    local chunks = {}
    local pos = 1
    while pos <= #packed do
        chunks[#chunks + 1] = packed:sub(pos, pos + 99)
        pos = pos + 100
    end
    if #chunks == 0 then chunks[1] = "" end
    local rev = os.time() % 1000000
    for round = 0, 1 do                                  -- se manda dos veces por si se pierde algo
        local base = round * 3.0
        queueSend(base, function() champConfigEvent({ active = active, title = title }) end)
        for i, c in ipairs(chunks) do
            queueSend(base + 0.2 * i, function()
                champStandingsEvent({ rev = rev, idx = i, total = #chunks, data = c })
            end)
        end
    end
    log("Datos de campeonato enviados (active=" .. tostring(active) .. ", " .. #chunks .. " bloques)")
end

-- ===== Grilla =====
local function carInfo(i)
    local name, brand = "", ""
    pcall(function() name = tostring(ac.getCarName(i) or "") end)
    pcall(function() brand = tostring(ac.getCarBrand(i) or "") end)
    if brand == "" and name ~= "" then brand = name:match("^(%S+)") or "" end
    return name, brand
end

local function buildGrid()
    local list = {}
    for _, c in ac.iterateCars() do
        local ok = false
        pcall(function() ok = c.isConnected end)
        if ok then
            local name = ""
            pcall(function() name = c:driverName() end)
            local carName, brand = carInfo(c.index)
            local qt = qualiTimes[name]
            if not qt then
                local bl = 0
                pcall(function() bl = c.bestLapTimeMs or 0 end)
                if bl and bl > 0 then qt = bl end
            end
            local rp = 0
            pcall(function() rp = c.racePosition or 0 end)
            list[#list + 1] = { name = name, carName = carName, brand = brand, time = qt, idx = c.index, racePos = rp }
        end
    end
    -- ¿Las posiciones de carrera ya reflejan la parrilla? (todas válidas y distintas)
    local seen, valid = {}, #list > 0
    for _, g in ipairs(list) do
        if g.racePos < 1 or seen[g.racePos] then valid = false break end
        seen[g.racePos] = true
    end
    if valid then
        table.sort(list, function(a, b) return a.racePos < b.racePos end)
    else
        table.sort(list, function(a, b)
            if a.time and b.time then return a.time < b.time end
            if a.time then return true end
            if b.time then return false end
            return a.idx < b.idx
        end)
    end
    for i, g in ipairs(list) do g.pos = i end
    return list
end

-- ===== Estado de la intro =====
local intro = {
    running = false, test = false,
    startRem = 0, total = 0, testT = 0,
    fly = 0, grid = 0, stand = 0,
    gridList = {}, standRows = {},
    cam = nil, camPos = nil, camLook = nil,
    pathOk = true, arrowsOk = true,
    lastSessionType = -1, done = false,
}

local function stageAt(e)
    if e < intro.fly then return 1, e / intro.fly end
    if e < intro.fly + intro.grid then return 2, (e - intro.fly) / intro.grid end
    if e < intro.total then return 3, (e - intro.fly - intro.grid) / intro.stand end
    return 4, 1
end

local function releaseCamera()
    if intro.cam then
        pcall(function() intro.cam:dispose() end)
        intro.cam = nil
    end
    intro.camPos, intro.camLook = nil, nil
end

local function endIntro(reason)
    if intro.running then log("Intro terminada (" .. tostring(reason) .. ")") end
    intro.running = false
    intro.test = false
    releaseCamera()
end

local function startIntro(remainingSeconds, isTest)
    if intro.running then return end
    local avail = remainingSeconds - 4
    if avail < 12 then
        log("No hay tiempo suficiente para la intro (" .. string.format("%.1f", remainingSeconds) .. " s)")
        intro.done = true
        return
    end
    intro.running = true
    intro.test = isTest or false
    intro.startRem = remainingSeconds
    intro.testT = 0
    intro.total = avail
    intro.fly = avail * 0.42
    intro.grid = avail * 0.30
    intro.stand = avail - intro.fly - intro.grid
    intro.gridList = buildGrid()
    intro.standRows = parseStandings(store.standings)
    intro.pathOk, intro.arrowsOk = true, true
    intro.done = true
    log(string.format("Intro iniciada: %.0f s (sobrevuelo %.0f / grilla %.0f / tabla %.0f), %d autos en grilla, %d en tabla",
        avail, intro.fly, intro.grid, intro.stand, #intro.gridList, #intro.standRows))
    local cam, err = ac.grabCamera("MGE intro de campeonato")
    if cam then
        intro.cam = cam
        cam.fov = 55
        cam.ownShare = 1
    else
        log("No se pudo tomar la cámara (" .. tostring(err) .. "): se muestran solo los carteles")
    end
end

local function elapsed()
    if intro.test then return intro.testT end
    return intro.startRem - (sim.timeToSessionStart or 0) / 1000
end

-- ===== Cámara =====
local function trackPoint(p)
    p = p % 1
    return ac.trackProgressToWorldCoordinate(p)
end

local function setCamera(pos, target, dt, smooth)
    local cam = intro.cam
    if not cam then return end
    if not intro.camPos then
        intro.camPos, intro.camLook = pos:clone(), target:clone()
    else
        local k = smooth and math.min(1, dt * smooth) or 1
        intro.camPos = intro.camPos + (pos - intro.camPos) * k
        intro.camLook = intro.camLook + (target - intro.camLook) * k
    end
    local dir = (intro.camLook - intro.camPos):normalize()
    cam.transform.position:set(intro.camPos)
    cam.transform.up:set(vec3(0, 1, 0))
    cam.transform.look:set(dir)
end

local flightProgress = 0

local function updateCameraFly(t, dt)
    local p = easeInOut(t)
    flightProgress = p
    local okAll, err = pcall(function()
        local height = 140 + 30 * math.sin(t * math.pi)
        local camP = p - 0.018
        local pos = trackPoint(camP) + vec3(0, height, 0)
        local target = trackPoint(p + 0.025)
        setCamera(pos, target, dt, 2.5)
        intro.cam.fov = 58
    end)
    if not okAll then
        if intro.pathOk then log("ERROR moviendo la cámara por el trazado: " .. tostring(err)) end
        intro.pathOk = false
        releaseCamera()
    end
end

local function gridAnchor()
    local g1 = intro.gridList[1]
    if not g1 then return nil end
    local sum, n = vec3(0, 0, 0), 0
    local fwd = nil
    for i = 1, math.min(4, #intro.gridList) do
        local c = ac.getCar(intro.gridList[i].idx)
        if c then
            sum = sum + c.position
            n = n + 1
            if i == 1 then fwd = c.look:clone() end
        end
    end
    if n == 0 or not fwd then return nil end
    fwd.y = 0
    if fwd:length() < 0.01 then return nil end
    return sum / n, fwd:normalize()
end

local function updateCameraGrid(t, dt)
    local okAll, err = pcall(function()
        local center, fwd = gridAnchor()
        if not center then return end
        local side = vec3(fwd.z, 0, -fwd.x)
        local back = 16 - 7 * easeInOut(t)
        local pos = center - fwd * back + vec3(0, 4.2, 0) + side * (2.5 * math.sin(t * 1.5))
        local target = center + fwd * 5 + vec3(0, 0.8, 0)
        setCamera(pos, target, dt, 3)
        intro.cam.fov = 42
    end)
    if not okAll then
        if intro.pathOk then log("ERROR en cámara de grilla: " .. tostring(err)) end
        releaseCamera()
    end
end

local function updateCameraStand(t, dt)
    local okAll, err = pcall(function()
        local center, fwd = gridAnchor()
        if not center then return end
        local side = vec3(fwd.z, 0, -fwd.x)
        local ang = math.rad(-35 + 70 * easeInOut(t))
        local r = 15
        local off = fwd * (-math.cos(ang) * r) + side * (math.sin(ang) * r)
        local pos = center + off + vec3(0, 3.6 + 1.5 * t, 0)
        local target = center + fwd * 3 + vec3(0, 0.8, 0)
        setCamera(pos, target, dt, 3)
        intro.cam.fov = 45
    end)
    if not okAll then releaseCamera() end
end

-- ===== Registro de tiempos de clasificación =====
local qualiTimer, lastSentBest = 0, 0
local function updateQuali(dt)
    qualiTimer = qualiTimer + dt
    if qualiTimer < 1.0 then return end
    qualiTimer = 0
    local name = car:driverName()
    local best = 0
    pcall(function() best = car.bestLapTimeMs or 0 end)
    if best and best > 0 then
        if not qualiTimes[name] or best < qualiTimes[name] then qualiTimes[name] = best end
        if best ~= lastSentBest then
            lastSentBest = best
            qualiTimeEvent({ timeMs = best })
        end
    end
end

-- ===== Update principal =====
local championshipActiveLogged = false

function script.update(dt)
    -- cola de envíos
    for i = #sendQueue, 1, -1 do
        local item = sendQueue[i]
        item.t = item.t - dt
        if item.t <= 0 then
            pcall(item.fn)
            table.remove(sendQueue, i)
        end
    end

    local stype = sim.raceSessionType
    if stype ~= intro.lastSessionType then
        log("Sesión: tipo " .. tostring(stype) .. ", timeToSessionStart=" .. tostring(sim.timeToSessionStart))
        if stype == ac.SessionType.Qualify then
            qualiTimes = {}
            lastSentBest = 0
        end
        intro.done = false
        introCancelled = false
        resentThisRace = false
        intro.lastSessionType = stype
        if intro.running and not intro.test then endIntro("cambió la sesión") end
    end

    if stype == ac.SessionType.Qualify then updateQuali(dt) end

    -- Disparo automático: solo en carrera, solo si la fecha es de campeonato
    if stype == ac.SessionType.Race and not intro.test then
        local rem = (sim.timeToSessionStart or 0) / 1000
        if armedAdmin and not resentThisRace and rem > 20 and rem <= introStartSeconds + 8 then
            resentThisRace = true
            broadcastChampionship()          -- los que llegaron tarde reciben título y tabla
        end
        if store.active == 1 and not intro.running and not intro.done and not introCancelled
            and rem > 0 and rem <= introStartSeconds then
            if not (sim.isReplayActive or sim.isInMainMenu) then
                startIntro(rem, false)
            end
        end
    end

    if intro.running then
        if intro.test then intro.testT = intro.testT + dt end
        local e = elapsed()
        if introCancelled and not intro.test then
            endIntro("cancelada por el admin")
        elseif sim.isReplayActive or sim.isInMainMenu then
            endIntro("replay/menú")
        elseif e >= intro.total then
            endIntro("fin")
        else
            local stage, t = stageAt(e)
            if intro.cam then
                if stage == 1 then updateCameraFly(t, dt)
                elseif stage == 2 then updateCameraGrid(t, dt)
                else updateCameraStand(t, dt) end
            end
        end
    end
end

-- ===== Flechas de sentido en el trazado (3D) =====
function script.draw3D()
    if not intro.running or not intro.arrowsOk then return end
    local stage = stageAt(elapsed())
    if stage ~= 1 then return end
    local ok, err = pcall(function()
        local p0 = flightProgress
        local step = 0.012
        for k = 0, 24 do
            local pa = p0 + k * step
            local a = trackPoint(pa) + vec3(0, 1.5, 0)
            local b = trackPoint(pa + step * 0.7) + vec3(0, 1.5, 0)
            local fade = 1 - k / 26
            render.debugArrow(a, b, 6, rgbm(1.0, 0.25, 0.1, fade))
        end
    end)
    if not ok then
        intro.arrowsOk = false
        log("No se pueden dibujar las flechas 3D (" .. tostring(err) .. "): el sentido se indica solo con texto")
    end
end

-- ===== Interfaz =====
local function fitText(text, maxW)
    if ui.measureText(text).x <= maxW then return text end
    local s = text
    while #s > 1 and ui.measureText(s .. "…").x > maxW do s = s:sub(1, #s - 1) end
    return s .. "…"
end

local function textAt(x, y, text, color)
    ui.setCursor(vec2(x, y))
    ui.pushStyleColor(ui.StyleColor.Text, color)
    ui.text(text)
    ui.popStyleColor()
end

local function textCentered(cx, y, text, color)
    local w = ui.measureText(text).x
    textAt(cx - w * 0.5, y, text, color)
end

local ACCENT = rgbm(0.86, 0.10, 0.10, 1)
local WHITE = rgbm(1, 1, 1, 1)
local GREY = rgbm(0.75, 0.75, 0.78, 1)

local function drawGridCard(x, y, w, h, g, alpha)
    ui.drawRectFilled(vec2(x, y), vec2(x + w, y + h), rgbm(0.04, 0.04, 0.05, 0.86 * alpha), 6)
    ui.drawRectFilled(vec2(x, y), vec2(x + 5, y + h), rgbm(ACCENT.r, ACCENT.g, ACCENT.b, alpha), 3)
    ui.pushFont(ui.Font.Huge)
    local posText = tostring(g.pos)
    textAt(x + 18, y + (h - ui.measureText(posText).y) * 0.5, posText, rgbm(1, 1, 1, alpha))
    ui.popFont()
    local textX = x + 70
    local rightW = 118
    ui.pushFont(ui.Font.Title)
    textAt(textX, y + 6, fitText(g.name, w - 70 - rightW - 10), rgbm(1, 1, 1, alpha))
    local tm = formatTime(g.time)
    local tw = ui.measureText(tm).x
    textAt(x + w - tw - 12, y + 6, tm, rgbm(1, 0.82, 0.2, alpha))
    ui.popFont()
    local sub = string.upper(g.brand ~= "" and g.brand or "") ..
        ((g.carName ~= "" and g.brand ~= "") and ("  ·  " .. g.carName) or g.carName)
    textAt(textX, y + h - 24, fitText(sub, w - 70 - 10), rgbm(0.75, 0.75, 0.78, alpha))
end

local function drawStageFly(w, h, t, alpha)
    -- título editable
    ui.pushFont(ui.Font.Huge)
    local title = string.upper(trim(store.title))
    if title == "" then title = "CAMPEONATO" end
    local tw = ui.measureText(title).x
    local boxW = math.min(w * 0.9, tw + 80)
    local x0 = (w - boxW) * 0.5
    local y0 = h * 0.12
    ui.drawRectFilled(vec2(x0, y0), vec2(x0 + boxW, y0 + 70), rgbm(0.04, 0.04, 0.05, 0.80 * alpha), 6)
    ui.drawRectFilled(vec2(x0, y0 + 64), vec2(x0 + boxW * clamp01(t * 3), y0 + 70), rgbm(ACCENT.r, ACCENT.g, ACCENT.b, alpha))
    textCentered(w * 0.5, y0 + 14, fitText(title, boxW - 40), rgbm(1, 1, 1, alpha))
    ui.popFont()

    -- sentido de carrera
    ui.pushFont(ui.Font.Title)
    local pulse = 0.65 + 0.35 * math.sin(sim.currentSessionTime / 220)
    local arrows = ""
    local n = (math.floor(sim.currentSessionTime / 250) % 3) + 1
    for _ = 1, n do arrows = arrows .. "▶" end
    textCentered(w * 0.5, h * 0.80, "SENTIDO DE CARRERA  " .. arrows, rgbm(1, 1, 1, alpha * pulse))
    ui.popFont()
end

local function drawStageGrid(w, h, t, alpha)
    local list = intro.gridList
    ui.pushFont(ui.Font.Huge)
    textCentered(w * 0.5, h * 0.11, "PARRILLA DE PARTIDA", rgbm(1, 1, 1, alpha))
    ui.popFont()
    if #list == 0 then
        ui.pushFont(ui.Font.Title)
        textCentered(w * 0.5, h * 0.45, "Sin pilotos en pista", rgbm(1, 1, 1, alpha))
        ui.popFont()
        return
    end
    local rowsTotal = math.ceil(#list / 2)
    local perPage = 6
    local pages = math.max(1, math.ceil(rowsTotal / perPage))
    local page = math.min(pages - 1, math.floor(t * pages))
    local cardW = math.min(430, w * 0.30)
    local cardH = 64
    local gap = 12
    local firstRow = page * perPage + 1
    local lastRow = math.min(rowsTotal, firstRow + perPage - 1)
    local startY = h * 0.24
    local pageT = (t * pages) - page
    local pageAlpha = alpha * clamp01(math.min(pageT * 6, (1 - pageT) * 6))
    for row = firstRow, lastRow do
        local y = startY + (row - firstRow) * (cardH + gap)
        local a = list[row * 2 - 1]
        local b = list[row * 2]
        local slide = (1 - clamp01(pageT * 5 - (row - firstRow) * 0.3)) * 60
        if a then drawGridCard(w * 0.03 - slide, y, cardW, cardH, a, pageAlpha) end
        if b then drawGridCard(w - w * 0.03 - cardW + slide, y, cardW, cardH, b, pageAlpha) end
    end
    if pages > 1 then
        ui.pushFont(ui.Font.Main)
        textCentered(w * 0.5, h * 0.88, string.format("%d / %d", page + 1, pages), rgbm(0.8, 0.8, 0.82, alpha))
        ui.popFont()
    end
end

local function drawStageStand(w, h, t, alpha)
    local rows = intro.standRows
    ui.pushFont(ui.Font.Huge)
    textCentered(w * 0.5, h * 0.10, "CAMPEONATO", rgbm(1, 1, 1, alpha))
    ui.popFont()
    ui.pushFont(ui.Font.Title)
    textCentered(w * 0.5, h * 0.10 + 46, "TABLA DE POSICIONES", rgbm(ACCENT.r, ACCENT.g, ACCENT.b, alpha))
    ui.popFont()
    if #rows == 0 then
        ui.pushFont(ui.Font.Title)
        textCentered(w * 0.5, h * 0.45, "Todavía no hay puntos cargados", rgbm(1, 1, 1, alpha))
        ui.popFont()
        return
    end
    local colCount = (#rows > 10) and 2 or 1
    local perCol = math.ceil(#rows / colCount)
    local rowH, gap = 44, 6
    local colW = math.min(470, w * 0.40)
    local totalW = colW * colCount + 24 * (colCount - 1)
    local x0 = (w - totalW) * 0.5
    local y0 = h * 0.26
    for i, r in ipairs(rows) do
        local col = math.floor((i - 1) / perCol)
        local rowIdx = (i - 1) % perCol
        local x = x0 + col * (colW + 24)
        local y = y0 + rowIdx * (rowH + gap)
        local appear = clamp01(t * 6 - i * 0.12)
        local a = alpha * appear
        local leader = (i == 1)
        ui.drawRectFilled(vec2(x, y), vec2(x + colW, y + rowH), rgbm(0.04, 0.04, 0.05, 0.86 * a), 5)
        ui.drawRectFilled(vec2(x, y), vec2(x + 5, y + rowH),
            leader and rgbm(1, 0.82, 0.2, a) or rgbm(ACCENT.r, ACCENT.g, ACCENT.b, a), 3)
        ui.pushFont(ui.Font.Title)
        local posText = tostring(i)
        textAt(x + 16, y + (rowH - ui.measureText(posText).y) * 0.5, posText,
            leader and rgbm(1, 0.82, 0.2, a) or rgbm(1, 1, 1, a))
        local pts = tostring(r.pts)
        local ptsW = ui.measureText(pts).x
        textAt(x + colW - ptsW - 14, y + (rowH - ui.measureText(pts).y) * 0.5, pts, rgbm(1, 0.82, 0.2, a))
        textAt(x + 62, y + (rowH - ui.measureText(r.name).y) * 0.5, fitText(r.name, colW - 62 - ptsW - 40), rgbm(1, 1, 1, a))
        ui.popFont()
    end
end

function script.drawUI()
    if not intro.running then return end
    local ok, err = pcall(function()
        local w, h = sim.windowWidth, sim.windowHeight
        local e = elapsed()
        local stage, t = stageAt(e)
        if stage == 4 then return end

        -- barras de cine
        local bar = h * 0.085
        ui.drawRectFilled(vec2(0, 0), vec2(w, bar), rgbm(0, 0, 0, 1))
        ui.drawRectFilled(vec2(0, h - bar), vec2(w, h), rgbm(0, 0, 0, 1))

        -- fundido a negro entre etapas y al inicio / final
        local stageStart = (stage == 1) and 0 or (stage == 2 and intro.fly or intro.fly + intro.grid)
        local stageLen = (stage == 1) and intro.fly or (stage == 2 and intro.grid or intro.stand)
        local sinceStart = e - stageStart
        local untilEnd = stageStart + stageLen - e
        local alpha = clamp01(math.min(sinceStart / 0.8, untilEnd / 0.8))

        if stage == 1 then drawStageFly(w, h, t, alpha)
        elseif stage == 2 then drawStageGrid(w, h, t, alpha)
        else drawStageStand(w, h, t, alpha) end

        local black = 1 - alpha
        if black > 0 then ui.drawRectFilled(vec2(0, 0), vec2(w, h), rgbm(0, 0, 0, black * 0.9)) end
    end)
    if not ok then log("ERROR dibujando intro: " .. tostring(err)) end
end

-- ===== Panel de admin =====
local ui_state = {
    title = nil, standings = nil, active = nil,
}

local function loadUiState()
    ui_state.title = tostring(store.title)
    ui_state.standings = tostring(store.standings)
    ui_state.active = (store.active == 1)
end

local function drawAdminPanel()
    local ok, err = pcall(function()
        if ui_state.title == nil then loadUiState() end
        ui.text("Intro de campeonato (solo con la opción activada)")
        ui_state.active = ui.checkbox("Esta fecha es de CAMPEONATO (hacer la intro)", ui_state.active)
        ui.text("Título (arriba de la intro):")
        ui_state.title = ui.inputText("##champTitle", ui_state.title)
        ui.text("Tabla del campeonato (una línea por piloto: Nombre, puntos):")
        ui_state.standings = ui.inputText("##champStand", ui_state.standings, nil, vec2(430, 220))
        if ui.button("Guardar y enviar a todos") then
            store.title = trim(ui_state.title)
            store.active = ui_state.active and 1 or 0
            store.standings = ui_state.standings
            broadcastChampionship()
            ui_state.standings = tostring(store.standings)   -- ya ordenada por puntos
            notify("Campeonato", "Guardado y enviado (" .. #parseStandings(store.standings) .. " pilotos)")
        end
        ui.sameLine()
        if ui.button("Cargar pilotos conectados") then
            local names = {}
            local existing = {}
            for _, r in ipairs(parseStandings(ui_state.standings)) do existing[r.name] = true end
            local text = trim(ui_state.standings)
            for _, c in ac.iterateCars() do
                local conn = false
                pcall(function() conn = c.isConnected end)
                if conn then
                    local n = c:driverName()
                    if not existing[n] then text = text .. (text ~= "" and "\n" or "") .. n .. ", 0" end
                end
            end
            ui_state.standings = text
        end
        if ui.button("Probar intro (solo yo)") then
            store.title = trim(ui_state.title)
            store.standings = ui_state.standings
            intro.done = false
            startIntro(46, true)
        end
        ui.sameLine()
        if ui.button("Cancelar intro de esta carrera") then
            introCancelEvent({ cancel = true })
            introCancelled = true
        end
        ui.text("Se envía a todos los pilotos conectados y queda guardado en cada PC.")
    end)
    if not ok then log("ERROR en panel de admin: " .. tostring(err)) end
end

ac.onOnlineWelcome(function(message, config)
    if config:get("CHAMPIONSHIP", "ADMIN_ONLY", 1) == 0 then
        adminFlag = ui.OnlineExtraFlags.None
    else
        adminFlag = ui.OnlineExtraFlags.Admin
    end
    introStartSeconds = config:get("CHAMPIONSHIP", "INTRO_START_SECONDS", 50)

    -- Valores iniciales desde Extra Options (solo si todavía no hay nada guardado)
    local cfgTitle = tostring(config:get("CHAMPIONSHIP", "TITLE", "") or "")
    if cfgTitle ~= "" and trim(store.title) == "" then store.title = cfgTitle end
    local cfgStand = tostring(config:get("CHAMPIONSHIP", "STANDINGS", "") or "")
    if cfgStand ~= "" and trim(store.standings) == "" then
        store.standings = (cfgStand:gsub("=", ", "):gsub(";", "\n"))
    end
    if config:get("CHAMPIONSHIP", "ACTIVE", 0) == 1 and store.active == 0 then store.active = 1 end
    log("Listo. Fecha de campeonato: " .. tostring(store.active == 1) .. ", título: '" .. tostring(store.title) ..
        "', pilotos en tabla: " .. #parseStandings(store.standings) .. ", intro a los " .. introStartSeconds .. " s")

    -- Botón simple: activar/desactivar la intro de campeonato (siempre funciona)
    ui.registerOnlineExtra(
        ui.Icons.Flag,
        "🏆 Campeonato: activar/desactivar intro",
        function() return true end,
        nil,
        function()
            store.active = (store.active == 1) and 0 or 1
            ui_state.active = (store.active == 1)
            broadcastChampionship()
            notify("Campeonato", store.active == 1 and "Intro ACTIVADA para esta fecha" or "Intro DESACTIVADA (fecha común)")
        end,
        adminFlag
    )

    -- Botón simple: reenviar título y tabla a todos
    ui.registerOnlineExtra(
        ui.Icons.Flag,
        "🏆 Campeonato: reenviar tabla",
        function() return true end,
        nil,
        function()
            broadcastChampionship()
            notify("Campeonato", "Título y tabla reenviados")
        end,
        adminFlag
    )

    -- Panel de edición (ventana) -- si esta versión de CSP no lo admite, quedan los botones de arriba
    local okReg, errReg = pcall(function()
        ui.registerOnlineExtra(
            ui.Icons.Flag,
            "🏆 Campeonato: editar título y tabla",
            function() return true end,
            function() drawAdminPanel() end,
            function() end,
            bit.bor(adminFlag, ui.OnlineExtraFlags.Tool)
        )
    end)
    if not okReg then log("No se pudo registrar el panel de edición: " .. tostring(errReg)) end
end)
