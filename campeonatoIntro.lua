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

local introStartSeconds = 350 -- [[VOICE_START]]   -- 10 s después del cambio qualy->carrera (espera de 60 s)
local adminFlag = ui.OnlineExtraFlags.Admin
local armedAdmin = false        -- true si ESTE cliente mandó datos (reenvía antes de la carrera)
local resentThisRace = false
local timesResent = false      -- ya reenvié mi tiempo de clasificación para esta carrera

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

local function formatGap(ms)
    if not ms or ms <= 0 then return "+0.000" end
    local total = math.floor(ms + 0.5)
    if total >= 60000 then
        return string.format("+%d:%02d.%03d", math.floor(total / 60000), math.floor((total % 60000) / 1000), total % 1000)
    end
    return string.format("+%d.%03d", math.floor(total / 1000), total % 1000)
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

local startIntroFn = nil      -- se asigna más abajo (startIntro)
local introTestEvent = ac.OnlineEvent({
    key = ac.StructItem.key("MGE Intro Test"),
    seconds = ac.StructItem.float(),
}, function(sender, message)
    log("Prueba de intro pedida por " .. sender:driverName() .. " (" .. tostring(message.seconds) .. " s)")
    if startIntroFn then startIntroFn(message.seconds, true) end
end, ac.SharedNamespace.ServerScript)

-- Cola de envíos espaciados (varios eventos en el mismo cuadro pueden perderse)
local sendQueue = {}
local function queueSend(delay, fn, keep) sendQueue[#sendQueue + 1] = { t = delay, fn = fn, keep = keep } end

local function broadcastChampionship()
    armedAdmin = true
    do                      -- descarta envíos viejos pendientes: solo vale el dato más reciente
        local kept = {}
        for _, it in ipairs(sendQueue) do if it.keep then kept[#kept + 1] = it end end
        sendQueue = kept
    end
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

local function buildGrid(preparing)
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
    -- Orden por tiempo de clasificación (respaldo y para comparar)
    local function byTime(x, y)
        if x.time and y.time and x.time ~= y.time then return x.time < y.time end
        if x.time and not y.time then return true end
        if y.time and not x.time then return false end
        if x.racePos ~= y.racePos and x.racePos > 0 and y.racePos > 0 then return x.racePos < y.racePos end
        return x.idx < y.idx
    end
    table.sort(list, byTime)
    local timeOrder = {}
    for i, g in ipairs(list) do timeOrder[i] = g.name end

    -- Orden REAL de la parrilla: cómo están puestos los autos en la pista (el servidor ya los acomodó según
    -- la clasificación). Así la presentación coincide siempre con lo que se ve, aunque a algún cliente le falte un tiempo.
    local okPhys = not preparing and pcall(function()
        if #list < 2 then error("pocos autos") end
        local fx, fz, n = 0, 0, 0
        local px, pz = {}, {}
        for _, g in ipairs(list) do
            local c = ac.getCar(g.idx)
            local look = c.look
            local l = math.sqrt(look.x * look.x + look.z * look.z)
            if l > 0.01 then fx = fx + look.x / l; fz = fz + look.z / l; n = n + 1 end
            px[#px + 1] = c.position.x; pz[#pz + 1] = c.position.z
        end
        if n == 0 then error("sin dirección") end
        local fl = math.sqrt(fx * fx + fz * fz)
        if fl < 0.5 then error("autos mirando a lados distintos") end
        fx, fz = fx / fl, fz / fl
        -- los que están lejos del grupo (boxes, etc.) no cuentan como parrilla: van al final, por tiempo
        table.sort(px); table.sort(pz)
        local mx, mz = px[math.ceil(#px / 2)], pz[math.ceil(#pz / 2)]
        local onGrid, off = {}, {}
        for _, g in ipairs(list) do
            local c = ac.getCar(g.idx)
            local dx, dz = c.position.x - mx, c.position.z - mz
            g.proj = c.position.x * fx + c.position.z * fz
            if math.sqrt(dx * dx + dz * dz) <= 300 then onGrid[#onGrid + 1] = g else off[#off + 1] = g end
        end
        if #onGrid < 2 then error("parrilla no detectada") end
        table.sort(onGrid, function(x, y) return x.proj > y.proj end)   -- el más adelantado es la pole
        table.sort(off, byTime)
        local out = {}
        for _, g in ipairs(onGrid) do out[#out + 1] = g end
        for _, g in ipairs(off) do out[#out + 1] = g end
        list = out
    end)
    if not preparing and not okPhys then log("Grilla: no se pudo leer el orden físico, se usa el de tiempos") end
    local parts, differs = {}, false
    for i, g in ipairs(list) do
        if timeOrder[i] ~= g.name then differs = true end
        parts[#parts + 1] = string.format("%d %s (%s)", i, g.name, g.time and formatTime(g.time) or "sin tiempo")
    end
    if not preparing then log("Grilla " .. (okPhys and "(orden físico)" or "(orden por tiempo)") .. (differs and " [DIFIERE del orden por tiempos]" or "") ..
        ": " .. table.concat(parts, " | ")) end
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
    pathOk = true, lastStage = 0,
    lastSessionType = -1, done = false,
}


-- RUBDRISTUDIO V0.7 REAL GRID DIRECTA. La clave no aparece en UI, pero es recuperable del LUA.
local voiceConfig = {["key"]="sk_021a5e4ca61239dff0e28508f2f607b9296cee568900848d",["voices"]={["JUANCA"]="DqD6qvo0iQRNe14t9qxU",["EMA"]="gRVZEBQuscYobkuhCfV3"},["text"]="Bienvenidos a M G E Server Argentina.",["default"]="EMA"}
local voiceStore = ac.storage({ voice = voiceConfig.default or 'EMA', volume = '0.85' }, 'rubdriIntroVoice06')
local voicePlayer, voiceCue, voiceStatus = nil, nil, 'Esperando clasificación'
local clips, pending, queue, failed = {}, {}, {}, {}
local inflight, voiceTick, blocked = 0, 0, false
local ranks = {'Primero','Segundo','Tercero','Cuarto','Quinto','Sexto','Séptimo','Octavo','Noveno','Décimo','Undécimo','Duodécimo','Decimotercero','Decimocuarto','Decimoquinto','Decimosexto','Decimoséptimo','Decimoctavo','Decimonoveno','Vigésimo'}
local function rankText(i) return ranks[i] or ('Puesto '..i) end
local function le(n,b) local s='' for i=1,b do s=s..string.char(n%256); n=math.floor(n/256) end return s end
local function waveHeader(n) return 'RIFF'..le(n+36,4)..'WAVEfmt '..le(16,4)..le(1,2)..le(1,2)..le(24000,4)..le(48000,4)..le(2,2)..le(16,2)..'data'..le(n,4) end
local function clipId(vid,text) return vid..'\0'..text end
local cacheReady=false
local function fileName(id)
    local a,b=17,29
    for i=1,#id do local c=id:byte(i); a=(a*131+c)%2147483647; b=(b*137+c)%2147483629 end
    local dir=ac.getFolder(ac.FolderID.Root)..'/cache/rubdri_intro06'
    if not cacheReady then
        io.createDir(dir)
        local probe=dir..'/write_probe.tmp'
        io.save(probe,'RUBDRI'); assert(io.fileSize(probe)==6)
        cacheReady=true
    end
    return dir..'/'..string.format('%08x_%08x.wav',a,b)
end
local function requestClip(vid,text)
    if not vid or vid=='' or not voiceConfig.key or voiceConfig.key=='' or blocked then return end
    if #text>500 then return end
    if not web or type(web.post)~='function' or not io or type(io.save)~='function' or type(io.createDir)~='function' or not ui.MediaPlayer then
        voiceStatus='CSP online: red, archivos o reproductor no disponibles'; blocked=true; log(voiceStatus); return
    end
    local id=clipId(vid,text)
    if clips[id] or pending[id] or failed[id] then return end
    local ok,path=pcall(fileName,id)
    if not ok then voiceStatus='CSP online: escritura de caché no autorizada o no disponible'; blocked=true; return end
    local found, size=pcall(function() return io.fileSize(path) end)
    if found and type(size)=='number' and size>44 and (size-44)%2==0 then clips[id]={url=path,sec=(size-44)/48000}; return end
    pending[id]=true; queue[#queue+1]={id=id,vid=vid,text=text,path=path}
end
local function pumpVoice()
    while not blocked and inflight<2 and #queue>0 do
        local job=table.remove(queue,1); inflight=inflight+1
        local ok=pcall(function()
            web.post('https://api.elevenlabs.io/v1/text-to-speech/'..job.vid..'?output_format=pcm_24000',
                {['xi-api-key']=voiceConfig.key,['Content-Type']='application/json',Accept='application/octet-stream'},
                JSON.stringify({text=job.text,model_id='eleven_multilingual_v2'}),function(err,res)
                    inflight=math.max(0,inflight-1); pending[job.id]=nil
                    local status=res and tonumber(res.status) or 0
                    if err or status~=200 or type(res.body)~='string' or #res.body<2 or #res.body%2~=0 or #res.body>5000000 then
                        failed[job.id]=true; voiceStatus='ElevenLabs: HTTP '..status..' (audio no disponible)'
                        if status==401 or status==403 or status==429 then blocked=true end
                        log(voiceStatus); return
                    end
                    local pcm=res.body
                    local saved=pcall(function() io.save(job.path,waveHeader(#pcm)..pcm); assert(io.fileSize(job.path)==#pcm+44) end)
                    if saved then clips[job.id]={url=job.path,sec=#pcm/48000}; voiceStatus='Preparando voces: '..#queue..' pendientes'
                    else failed[job.id]=true; blocked=true; voiceStatus='CSP: escritura de audio no permitida'; log(voiceStatus) end
                end)
        end)
        if not ok then inflight=math.max(0,inflight-1); pending[job.id]=nil; failed[job.id]=true; blocked=true; voiceStatus='CSP: solicitud HTTPS no disponible'; log(voiceStatus) end
    end
end
local function nameText(g) return trim(g.name):sub(1,150)..'.' end
local function prepareVoices(grid,title)
    local vid=(voiceConfig.voices or {})[voiceStore.voice]
    if not vid then return end
    requestClip(vid,(voiceConfig.text or 'Bienvenidos a una nueva fecha.')..' '..trim(title)..'. La clasificación nos ha entregado la siguiente grilla de largada.')
    for i,g in ipairs(grid) do if i<=40 and trim(g.name)~='' then requestClip(vid,rankText(i)..'.'); requestClip(vid,nameText(g)) end end
end
local function stopVoice()
    if voicePlayer then pcall(function() voicePlayer:pause() end) end
    voicePlayer,voiceCue=nil,nil
end
local function playVoice(c,cue)
    if voiceCue==cue then return end
    if not c then return end
    stopVoice(); voiceCue=cue
    local ok=pcall(function()
        voicePlayer=ui.MediaPlayer(); voicePlayer:setAutoPlay(false); voicePlayer:setSource(c.url)
        voicePlayer:setVolume(math.max(0,math.min(1,tonumber(voiceStore.volume) or 0.85))); voicePlayer:play()
    end)
    if not ok then voiceStatus='CSP: error al reproducir audio'; log(voiceStatus) end
end
local function getVoicePlan(grid,title,hasStand)
    local vid=(voiceConfig.voices or {})[voiceStore.voice]
    if not vid or blocked or #grid==0 or #grid>40 then return nil end
    local p={vid=vid,fly=22,slot=7,missing=0, introText=(voiceConfig.text or 'Bienvenidos a una nueva fecha.')..' '..trim(title)..'. La clasificación nos ha entregado la siguiente grilla de largada.'}
    for i,g in ipairs(grid) do if not clips[clipId(vid,rankText(i)..'.')] or not clips[clipId(vid,nameText(g))] then p.missing=p.missing+1 end end
    p.total=p.fly+3+math.max(1,#grid)*p.slot+4.5*math.ceil(math.max(1,#grid)/12)+(hasStand and 7 or 0)
    return p
end
local function updateVoice(e,stage,t)
    local p=intro.voicePlan; if not p then return end
    if stage==1 then
        if e<1 then playVoice(clips[clipId(p.vid,p.introText)],'bienvenida') elseif e>=p.fly-0.5 then stopVoice() end
    elseif stage==2 then
        local ts=t*intro.grid-intro.trans
        if ts<0 then stopVoice(); return end
        local k=math.floor(ts/intro.slot)+1; local g=intro.gridList[k]
        if not g then stopVoice(); return end
        local offset=ts-(k-1)*intro.slot
        local rank=clips[clipId(p.vid,rankText(k)..'.')]; local name=clips[clipId(p.vid,nameText(g))]
        if offset<2.2 then
            if offset<0.7 or voiceCue=='puesto '..k then playVoice(rank,'puesto '..k) else stopVoice() end
        elseif offset<6.7 then
            if offset<2.9 or voiceCue=='piloto '..k then playVoice(name,'piloto '..k) else stopVoice() end
        else stopVoice() end
    else stopVoice() end
end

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
    if intro.running then
        log(string.format("Intro terminada (%s) | faltaban %.2f s para la largada | duró %.1f s | hora PC %s",
            tostring(reason), (sim.timeToSessionStart or 0) / 1000, intro.testT or 0, tostring(os.date("%H:%M:%S"))))
    end
    stopVoice()
    intro.voicePlan = nil
    intro.running = false
    intro.test = false
    releaseCamera()
end

-- Segundos que faltan para la largada (con respaldo por si timeToSessionStart no viene informado)
local function remainingToStart()
    local r = (sim.timeToSessionStart or 0) / 1000
    if r > 0 then return r end
    local ct = sim.currentSessionTime or 0
    if ct < 0 then return -ct / 1000 end
    return 0
end

local OVERVIEW_HOLD, PULL_BACK
local INTRO_DURATION, INTRO_END_MARGIN = 40, 10
local SUMMARY_PER_PAGE = 12     -- autos por página en el panel final de la grilla
local samplePath, calibrateHandedness
local function startIntro(remainingSeconds, isTest)
    if intro.running then return end
    -- La intro dura INTRO_DURATION s y termina INTRO_END_MARGIN s antes de la largada
    local preparedGrid = buildGrid()
    local preparedStand = parseStandings(store.standings)
    prepareVoices(preparedGrid,store.title); pumpVoice()
    local plan = getVoicePlan(preparedGrid, store.title, #preparedStand>0)
    if plan and remainingSeconds-INTRO_END_MARGIN < plan.total and not isTest then
        voiceStatus = "Espera insuficiente: se necesitan " .. math.ceil(plan.total+INTRO_END_MARGIN) .. " segundos"
        log(voiceStatus); plan = nil
    end
    stopVoice(); intro.voicePlan = plan
    if plan then voiceStatus = "Locución: nombres pendientes al iniciar: " .. plan.missing end
    local avail = plan and plan.total or math.min(INTRO_DURATION, remainingSeconds - INTRO_END_MARGIN)
    if isTest and plan then remainingSeconds = avail + INTRO_END_MARGIN end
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
    intro.fly = plan and plan.fly or math.max(13, avail * 0.32)
    intro.gridList = preparedGrid
    local n = #intro.gridList
    local trans = 3.0                                  -- descenso desde el mapa hasta el primer auto
    intro.standRows = preparedStand
    local hasStand = #intro.standRows > 0              -- sin pilotos cargados no hay tabla de campeonato
    local tableMin = hasStand and (plan and 7 or (avail * 0.15)) or 0
    local gridMax = avail - intro.fly - tableMin
    if n > 0 then
        local summary = 4.5 * math.ceil(n / SUMMARY_PER_PAGE)   -- paneles con la grilla completa al final (uno por página)
        local slot = math.min(3.6, (gridMax - trans - summary) / n)
        intro.slot = plan and plan.slot or math.max(0.6, slot)
        intro.trans = trans
        intro.summary = summary
        intro.grid = trans + n * intro.slot + summary
    else
        intro.slot, intro.trans, intro.summary, intro.grid = 1, 1, 0, 4
    end
    if hasStand then
        intro.stand = avail - intro.fly - intro.grid    -- lo que sobra va a la tabla del campeonato
    else
        intro.stand = 0
        -- sin tabla: el tiempo que sobra lo toma el panel final de la grilla, y la intro dura igual
        local spare = avail - intro.fly - intro.grid
        if n > 0 and spare > 0 then
            intro.summary = intro.summary + spare
            intro.grid = intro.grid + spare
        end
        intro.total = intro.fly + intro.grid
    end
    if not isTest then intro.total = math.min(intro.total, remainingSeconds - INTRO_END_MARGIN) end
    intro.fastest = nil
    for _, g in ipairs(intro.gridList) do
        if g.time and (not intro.fastest or g.time < intro.fastest) then intro.fastest = g.time end
    end
    intro.pathOk = true
    intro.lastStage = 0
    intro.bFrom, intro.gFrom, intro.mapProgress = nil, nil, 0
    intro.path, intro.mapCam, intro.gridRight, intro.gridRef = nil, nil, nil, nil
    intro.latSign = {}
    intro.done = true
    calibrateHandedness()
    local okPath, errPath = pcall(samplePath)
    if not okPath then
        intro.path = nil
        log("No se pudo leer el trazado del circuito (" .. tostring(errPath) .. "): se omite el mapa")
    end
    log(string.format("Intro iniciada: %.0f s (mapa %.0f / grilla %.0f / tabla %.0f), %d autos en grilla, %d en tabla | faltaban %.2f s para la largada | hora PC %s",
        avail, intro.fly, intro.grid, intro.stand, #intro.gridList, #intro.standRows, remainingSeconds, tostring(os.date("%H:%M:%S"))))
    local cam, err = ac.grabCamera("MGE intro de campeonato")
    if cam then
        intro.cam = cam
        cam.fov = 55
        cam.ownShare = 1
    else
        log("No se pudo tomar la cámara (" .. tostring(err) .. "): se muestran solo los carteles")
    end
end

startIntroFn = startIntro

-- Arranque real coordinado: el admin que ya mandó los datos dispara la intro en todos los clientes,
-- aunque alguno tenga mal la bandera "activa" o no haya detectado el momento
local introStartEvent = ac.OnlineEvent({
    key = ac.StructItem.key("MGE Intro Start"),
    seconds = ac.StructItem.float(),
}, function(sender, message)
    if sim.raceSessionType ~= ac.SessionType.Race or intro.running or introCancelled then return end
    log("Arranque de intro pedido por " .. sender:driverName() .. " (" .. tostring(message.seconds) .. " s)")
    local r = remainingToStart()
    if r > 12 then startIntro(r, false) end
end, ac.SharedNamespace.ServerScript)

-- Prueba para todos: primero reenvía título y tabla, y recién después dispara la intro de prueba
local function testIntroForAll()
    broadcastChampionship()
    local delay = 3.0
    queueSend(delay, function() introTestEvent({ seconds = 50 }) end)
    -- el que manda no siempre recibe su propio evento: arranca la suya a la vez
    -- (si ya arrancó por el eco, startIntro no hace nada porque ya está corriendo)
    queueSend(delay + 0.05, function() startIntro(INTRO_DURATION + INTRO_END_MARGIN, true) end)
    log("Prueba de intro para todos programada en " .. delay .. " s")
end

local function elapsed()
    if intro.test then return intro.testT end
    return intro.startRem - remainingToStart()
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

-- Trazado del circuito, muestreado una vez al arrancar la intro
samplePath = function()
    local pts = {}
    local N = 260
    local cx, cz = 0, 0
    for i = 0, N do
        local pt = trackPoint(i / N)
        pts[i + 1] = vec3(pt.x, pt.y, pt.z)
        cx = cx + pt.x
        cz = cz + pt.z
    end
    cx, cz = cx / (N + 1), cz / (N + 1)
    local cy = 0
    local R = 1
    for _, pt in ipairs(pts) do
        cy = cy + pt.y
        local d = math.sqrt((pt.x - cx) ^ 2 + (pt.z - cz) ^ 2)
        if d > R then R = d end
    end
    cy = cy / #pts
    intro.path = { pts = pts, center = vec3(cx, cy, cz), radius = R }
end

OVERVIEW_HOLD = 3.2    -- segundos finales con el circuito completo a la vista
PULL_BACK = 2.2        -- segundos que tarda la cámara en alejarse hasta la vista cenital
local OVERVIEW_FOV = 50
local FLY_FOV = 78

local function lerpVec(a, b, s) return a + (b - a) * s end

-- Cámara "del piloto": va sobre el asfalto, a la altura de un auto, mirando hacia adelante
local function flyCamPose(p)
    local pos = trackPoint(p) + vec3(0, 1.5, 0)
    local target = trackPoint(p + 0.007) + vec3(0, 1.1, 0)
    return pos, target
end

-- Vista cenital con todo el circuito
local function overviewPose()
    local pitch = math.rad(84)
    local look = vec3(math.cos(pitch) * 0, -math.sin(pitch), math.cos(pitch))
    local dist = intro.path.radius * 2.55 / math.tan(math.rad(OVERVIEW_FOV * 0.5)) * 0.58
    return intro.path.center - look * dist, intro.path.center
end

local function publishMapCam()
    if not (intro.cam and intro.camPos and intro.camLook) then return end
    intro.mapCam = {
        pos = intro.camPos:clone(),
        look = (intro.camLook - intro.camPos):normalize(),
        fov = intro.cam.fov,
    }
end

-- Etapa 1: recorrido "manejando" por la pista, y al terminar la vuelta la cámara sube a la vista aérea del circuito completo
local function updateCameraFly(t, dt)
    if not intro.path then return end
    local okAll, err = pcall(function()
        local drawT = t * intro.fly
        local tracePhase = math.max(4, intro.fly - OVERVIEW_HOLD - PULL_BACK)
        if drawT < tracePhase then
            intro.driving = true
            local lin = clamp01(drawT / tracePhase)
            local p = lin * 0.8 + easeInOut(lin) * 0.2
            local pos, target = flyCamPose(p)
            setCamera(pos, target, dt, 14)
            intro.cam.fov = FLY_FOV
            intro.mapProgress = p
        else
            intro.driving = false
            intro.mapProgress = 1
            if not intro.bFrom then
                intro.bFrom = { pos = intro.camPos:clone(), look = intro.camLook:clone(), fov = intro.cam.fov }
            end
            local pos, target = overviewPose()
            local s = easeInOut(clamp01((drawT - tracePhase) / PULL_BACK))
            setCamera(lerpVec(intro.bFrom.pos, pos, s), lerpVec(intro.bFrom.look, target, s), dt, nil)
            intro.cam.fov = intro.bFrom.fov + (OVERVIEW_FOV - intro.bFrom.fov) * s
        end
        publishMapCam()
    end)
    if not okAll then
        if intro.pathOk then log("ERROR moviendo la cámara aérea: " .. tostring(err)) end
        intro.pathOk = false
        intro.path = nil
        releaseCamera()
    end
end

-- Lado "derecho" de la pantalla según el sentido real de los ejes del juego (se calibra con un auto)
local handedness = 1
calibrateHandedness = function()
    handedness = 1
    pcall(function()
        local g = intro.gridList[1]
        local c = g and ac.getCar(g.idx)
        if not c then return end
        local look, up, side = c.look, c.up, c.side
        -- cross(up, look): (up.y*look.z - up.z*look.y, up.z*look.x - up.x*look.z, up.x*look.y - up.y*look.x)
        local cx = up.y * look.z - up.z * look.y
        local cy = up.z * look.x - up.x * look.z
        local cz = up.x * look.y - up.y * look.x
        local d = cx * side.x + cy * side.y + cz * side.z
        if d < 0 then handedness = -1 end
    end)
    log("Calibración de lados: " .. handedness)
end

-- Grilla vista de frente: la cámara se pone adelante de la fila y mira hacia atrás, hacia los autos
local function gridRowCenter(row)
    local list = intro.gridList
    local sum, n = vec3(0, 0, 0), 0
    for k = row * 2 - 1, row * 2 do
        local g = list[k]
        local c = g and ac.getCar(g.idx)
        if c then sum = sum + c.position; n = n + 1 end
    end
    if n == 0 then return nil end
    return sum / n
end

local function gridForward()
    local g1 = intro.gridList[1]
    local c = g1 and ac.getCar(g1.idx)
    if not c then return nil end
    local fwd = c.look:clone()
    fwd.y = 0
    if fwd:length() < 0.01 then return nil end
    return fwd:normalize()
end

local PER_PAGE = 6

local function gridPages()
    local rowsTotal = math.ceil(#intro.gridList / 2)
    return rowsTotal, math.max(1, math.ceil(rowsTotal / PER_PAGE))
end

-- Lado (+1 derecha / -1 izquierda, mirando en el sentido de marcha) en que está un auto dentro de la parrilla.
-- Se calcula una vez y se guarda: con un auto solo (o el último de una fila impar) la diferencia con el
-- centro de la fila es ruido y el signo parpadeaba de un cuadro a otro.
local function carSide(g, c, ref, carRight)
    intro.latSign = intro.latSign or {}
    local cached = intro.latSign[g.idx]
    if cached then return cached end
    local lat = (c.position.x - ref.x) * carRight.x + (c.position.z - ref.z) * carRight.z
    local sgn
    if math.abs(lat) >= 0.6 then sgn = (lat >= 0) and 1 or -1 else sgn = 1 end
    intro.latSign[g.idx] = sgn
    return sgn
end

-- Pose de cámara para un auto: de frente, un poco hacia afuera de la parrilla, baja
local function carPose(k, fwd)
    local g = intro.gridList[k]
    local c = g and ac.getCar(g.idx)
    if not c then return nil end
    local carRight = vec3(fwd.z, 0, -fwd.x) * handedness            -- derecha del sentido de marcha
    local ref = intro.gridRef or c.position
    local outward = carSide(g, c, ref, carRight)
    local pos = c.position + fwd * 7.2 + carRight * (3.3 * outward) + vec3(0, 1.25, 0)
    local target = c.position + vec3(0, 0.55, 0) - fwd * 0.4
    return pos, target
end

-- Índice del auto en pantalla y avance (0..1) dentro de su tramo, según el tiempo de la etapa
local function currentCar(t)
    local n = #intro.gridList
    local ts = t * intro.grid
    local u = (ts - intro.trans) / intro.slot
    if n == 0 or u < 0 then return 0, 0 end
    if u >= n then
        -- panel final: tau = avance (0..1) dentro del panel
        return n + 1, clamp01((ts - intro.trans - n * intro.slot) / math.max(0.1, intro.summary or 1))
    end
    local k = math.floor(u) + 1
    return k, u - math.floor(u)
end

local gridAnchor
local function updateCameraGrid(t, dt)
    local okAll, err = pcall(function()
        local fwd = gridForward()
        if not fwd then return end
        local right = vec3(-fwd.z, 0, fwd.x) * handedness            -- derecha de la cámara (mira hacia atrás)
        intro.gridRight = right
        intro.gridRef = gridRowCenter(1)

        local ts = t * intro.grid
        local k, tau = currentCar(t)
        local pos, target, fov
        if k == 0 then
            -- descenso continuo desde la vista cenital del circuito hasta el primer auto
            local p1, t1 = carPose(1, fwd)
            if not p1 then return end
            if intro.camPos and intro.cam then
                if not intro.gFrom then
                    intro.gFrom = { pos = intro.camPos:clone(), look = intro.camLook:clone(), fov = intro.cam.fov }
                end
                local s = easeInOut(clamp01(ts / intro.trans))
                pos = lerpVec(intro.gFrom.pos, p1, s)
                target = lerpVec(intro.gFrom.look, t1, s)
                fov = intro.gFrom.fov + (40 - intro.gFrom.fov) * s
                setCamera(pos, target, dt, nil)
                intro.cam.fov = fov
                publishMapCam()
                return
            end
            pos, target, fov = p1, t1, 40
        elseif k > #intro.gridList then
            -- panel final: la cámara se abre a un plano general de la parrilla
            local pL, tL = carPose(#intro.gridList, fwd)
            local center = gridAnchor()
            if not (pL and center) then return end
            local pW = center + fwd * 16 + vec3(0, 4.2, 0)
            local tW = center - fwd * 2 + vec3(0, 0.8, 0)
            local s2 = easeInOut(clamp01(tau / 0.35))
            pos, target = lerpVec(pL, pW, s2), lerpVec(tL, tW, s2)
            fov = 40 + 8 * s2
        else
            -- mantiene el plano sobre el auto k y pasa al siguiente en el último tramo de su turno
            local pA, tA = carPose(k, fwd)
            if not pA then return end
            pos, target = pA, tA
            if k < #intro.gridList then
                local pB, tB = carPose(k + 1, fwd)
                if pB then
                    local s = easeInOut(clamp01((tau - 0.58) / 0.42))
                    pos = lerpVec(pA, pB, s)
                    target = lerpVec(tA, tB, s)
                end
            end
            -- leve avance de cámara mientras se muestra el auto
            pos = pos - fwd * (0.9 * (1 - tau)) * (k < #intro.gridList and 1 or 0.5)
            fov = 40
        end
        setCamera(pos, target, dt, nil)
        intro.cam.fov = fov
    end)
    if not okAll then
        log("ERROR en cámara de grilla: " .. tostring(err))
        releaseCamera()
    end
end

gridAnchor = function()
    local g1 = intro.gridList[1]
    if not g1 then return nil end
    local sum, n = vec3(0, 0, 0), 0
    for i = 1, math.min(4, #intro.gridList) do
        local c = ac.getCar(intro.gridList[i].idx)
        if c then sum = sum + c.position; n = n + 1 end
    end
    local fwd = gridForward()
    if n == 0 or not fwd then return nil end
    return sum / n, fwd
end

local function updateCameraStand(t, dt)
    local okAll, err = pcall(function()
        local center, fwd = gridAnchor()
        if not center then return end
        local side = vec3(fwd.z, 0, -fwd.x)
        local ang = math.rad(-35 + 70 * easeInOut(t))
        local r = 15
        local off = fwd * (math.cos(ang) * r) + side * (math.sin(ang) * r)
        local pos = center + off + vec3(0, 3.6 + 1.5 * t, 0)
        local target = center - fwd * 3 + vec3(0, 0.8, 0)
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

local uptime, lastToggleAt = 0, -10
local diagTimer = 0
function script.update(dt)
    uptime = uptime + dt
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
        timesResent = false
        intro.lastSessionType = stype
        if intro.running and not intro.test then endIntro("cambió la sesión") end
    end

    if stype == ac.SessionType.Qualify then updateQuali(dt) end
    voiceTick=voiceTick+dt
    if voiceTick>=1 then
        voiceTick=0
        if store.active==1 and (stype==ac.SessionType.Qualify or (stype==ac.SessionType.Race and not intro.done and remainingToStart()>0)) then
            prepareVoices(buildGrid(true),store.title)
        end
        pumpVoice()
    end

    -- Disparo automático: solo en carrera, solo si la fecha es de campeonato
    if stype == ac.SessionType.Race and not intro.test then
        local rem = remainingToStart()
        -- cada cliente reenvía su tiempo de clasificación antes de la intro (los que entraron tarde no lo recibieron)
        if not timesResent and rem > 0 and rem <= introStartSeconds + 25 then
            timesResent = true
            local mine = qualiTimes[car:driverName()]
            if mine and mine > 0 then
                queueSend(1 + (car.index or 0) * 0.35, function() qualiTimeEvent({ timeMs = mine }) end, true)
            end
        end
        if armedAdmin and not resentThisRace and rem > 20 and rem <= introStartSeconds + 8 then
            resentThisRace = true
            broadcastChampionship()          -- los que llegaron tarde reciben título y tabla
        end
        if store.active == 1 and not intro.running and not intro.done and not introCancelled
            and rem > 0 and rem <= introStartSeconds then
            if not (sim.isReplayActive or sim.isInMainMenu) then
                if armedAdmin then
                    -- avisa a todos (el eco no llega al que envía: arranca la suya directamente)
                    pcall(function() introStartEvent({ seconds = rem }) end)
                end
                startIntro(rem, false)
            end
        end
        -- diagnóstico: una línea cada 5 s antes de largar, para ver por qué no arranca si pasa
        diagTimer = diagTimer + dt
        if diagTimer >= 5 and rem > 0 and rem < introStartSeconds + 15 then
            diagTimer = 0
            log(string.format("Auto: faltan %.0f s | activa=%s | corriendo=%s | ya_hecha=%s | cancelada=%s | admin=%s",
                rem, tostring(store.active == 1), tostring(intro.running), tostring(intro.done),
                tostring(introCancelled), tostring(armedAdmin)))
        end
    end

    if intro.running then
        if intro.test then intro.testT = intro.testT + dt end
        local e = elapsed()
        if introCancelled and not intro.test then
            endIntro("cancelada por el admin")
        elseif sim.isReplayActive or sim.isInMainMenu then
            endIntro("replay/menú")
        elseif not intro.test and remainingToStart() <= INTRO_END_MARGIN then
            endIntro("margen antes de largada")
        elseif e >= intro.total then
            endIntro("fin")
        else
            local stage, t = stageAt(e)
            if stage ~= intro.lastStage then
                intro.lastStage = stage
                intro.bFrom, intro.gFrom = nil, nil
                if stage ~= 2 then
                    intro.camPos, intro.camLook = nil, nil  -- corte limpio (tapado por el fundido a negro); mapa -> grilla es continuo
                end
            end
            if stage == 2 and not intro.cam then
                local okRef = pcall(function()
                    local fwd = gridForward()
                    if fwd then
                        intro.gridRight = vec3(-fwd.z, 0, fwd.x) * handedness
                        intro.gridRef = gridRowCenter(1)
                    end
                end)
            end
            updateVoice(e, stage, t)
            if intro.cam then
                if stage == 1 then updateCameraFly(t, dt)
                elseif stage == 2 then updateCameraGrid(t, dt)
                else updateCameraStand(t, dt) end
            end
        end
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

-- Tipografía de carrera (estilo Turismo Carretera: condensada, negra, inclinada). Si falla, usa la fuente común.
local RACE_FONT = "Bahnschrift;Weight=Bold;Style=Italic;Stretch=Condensed"
local raceFontOk = true
local function raceText(text, size, x, y, col, rightAlign)
    if not raceFontOk then return false end
    local okPush = pcall(function() ui.pushDWriteFont(RACE_FONT) end)
    if not okPush then raceFontOk = false return false end
    local ok = pcall(function()
        local px = x
        if rightAlign then px = x - ui.measureDWriteText(text, size).x end
        ui.dwriteDrawText(text, size, vec2(px, y), col)
    end)
    pcall(function() ui.popDWriteFont() end)
    if not ok then raceFontOk = false end
    return ok
end

local function drawGridCard(x, y, w, h, g, alpha)
    local sc = h / 104                                  -- la tarjeta se escala si hay muchos autos
    local small = h < 88
    ui.drawRectFilled(vec2(x, y), vec2(x + w, y + h), rgbm(0.04, 0.04, 0.05, 0.88 * alpha), 8)
    ui.drawRectFilled(vec2(x, y), vec2(x + 6, y + h), rgbm(ACCENT.r, ACCENT.g, ACCENT.b, alpha), 3)
    local posText = tostring(g.pos)
    local psize = 64 * sc
    if not raceText(posText, psize, x + 22 * sc, y + (h - psize) * 0.5 - 4 * sc, rgbm(1, 1, 1, alpha)) then
        ui.pushFont(ui.Font.Huge)
        textAt(x + 20, y + (h - ui.measureText(posText).y) * 0.5, posText, rgbm(1, 1, 1, alpha))
        ui.popFont()
    end
    local textX = x + 82 * sc
    local rightW = 150 * sc
    ui.pushFont(small and ui.Font.Main or ui.Font.Title)
    textAt(textX, y + 10 * sc, fitText(g.name, w - 82 * sc - rightW - 10), rgbm(1, 1, 1, alpha))
    ui.popFont()
    local tm = formatTime(g.time)
    if not raceText(tm, 34 * sc, x + w - 16, y + 4 * sc, rgbm(1, 0.82, 0.2, alpha), true) then
        ui.pushFont(ui.Font.Title)
        textAt(x + w - ui.measureText(tm).x - 14, y + 10, tm, rgbm(1, 0.82, 0.2, alpha))
        ui.popFont()
    end
    if g.time and intro.fastest then
        local isFastest = (g.time == intro.fastest)
        local gapText = isFastest and "POLE" or formatGap(math.max(0, g.time - intro.fastest))
        local col = isFastest and rgbm(ACCENT.r, ACCENT.g, ACCENT.b, alpha) or rgbm(0.82, 0.82, 0.86, alpha)
        if not raceText(gapText, 26 * sc, x + w - 16, y + h - 40 * sc, col, true) then
            ui.pushFont(ui.Font.Title)
            textAt(x + w - ui.measureText(gapText).x - 14, y + h - 34, gapText, col)
            ui.popFont()
        end
    end
    local sub = string.upper(g.brand ~= "" and g.brand or "") ..
        ((g.carName ~= "" and g.brand ~= "") and ("  ·  " .. g.carName) or g.carName)
    textAt(textX, y + h - 30 * sc, fitText(sub, w - 82 * sc - 110 * sc), rgbm(0.75, 0.75, 0.78, alpha))
end

-- Proyección propia (conocemos la cámara exacta que estamos poniendo)
local function project(pt, w, h)
    local m = intro.mapCam
    if not m then return nil end
    local look = m.look
    local right = vec3(look.z, 0, -look.x) * handedness
    local rl = right:length()
    if rl < 1e-4 then return nil end
    right = right / rl
    -- "arriba" de la cámara: el arriba del mundo proyectado perpendicular a la mirada
    local up = vec3(-look.x * look.y, 1 - look.y * look.y, -look.z * look.y)
    local ul = up:length()
    if ul < 1e-4 then return nil end
    up = up / ul
    local v = pt - m.pos
    local z = v.x * look.x + v.y * look.y + v.z * look.z
    if z < 4 then return nil end
    local x = v.x * right.x + v.y * right.y + v.z * right.z
    local y = v.x * up.x + v.y * up.y + v.z * up.z
    local tf = math.tan(math.rad(m.fov * 0.5))
    local aspect = w / h
    return vec2(w * 0.5 + (x / (z * tf * aspect)) * w * 0.5, h * 0.5 - (y / (z * tf)) * h * 0.5)
end

local lineOk = true
local function segment(a, b, color, thick)
    -- puntos cerca del plano de la cámara se proyectan a coordenadas enormes: se descartan
    local lim = 5000
    if math.abs(a.x) > lim or math.abs(a.y) > lim or math.abs(b.x) > lim or math.abs(b.y) > lim then return end
    if lineOk then
        local ok = pcall(function() ui.drawLine(a, b, color, thick) end)
        if ok then return end
        lineOk = false
        log("ui.drawLine no disponible: se dibuja el trazo con puntos")
    end
    ui.drawCircleFilled(a, thick * 0.5, color, 8)
end

-- Trazo del circuito: contorno tenue, trazo rojo recorrido y punto blanco en la cabeza
local MAP_REVERSE = false  -- invertir el orden del recorrido en el mapa
local MAP_MIRROR = true    -- espejar el mapa horizontalmente (el dibujo salía al revés; false si algún circuito sale mal)
-- Mapa 2D propio: el circuito visto desde arriba (x derecha, z arriba), independiente de la cámara 3D
local function drawMapTrail(w, h, alpha)
    if not intro.path then return end
    local pts = intro.path.pts
    local n = #pts
    if n < 2 then return end
    local P = intro.path
    if not P.bounds then
        local x0, x1, z0, z1 = 1e12, -1e12, 1e12, -1e12
        for _, q in ipairs(pts) do
            if q.x < x0 then x0 = q.x end
            if q.x > x1 then x1 = q.x end
            if q.z < z0 then z0 = q.z end
            if q.z > z1 then z1 = q.z end
        end
        P.bounds = { x0, x1, z0, z1 }
    end
    local x0, x1, z0, z1 = P.bounds[1], P.bounds[2], P.bounds[3], P.bounds[4]
    local areaW, areaH = w * 0.72, h * 0.58
    local scale = math.min(areaW / math.max(1, x1 - x0), areaH / math.max(1, z1 - z0))
    local cx, cy = w * 0.5, h * 0.54
    local mx, mz = (x0 + x1) * 0.5, (z0 + z1) * 0.5
    local sp = {}
    for i = 1, n do
        sp[i] = vec2(cx + (pts[i].x - mx) * scale * (MAP_MIRROR and -1 or 1), cy - (pts[i].z - mz) * scale)
    end
    -- el recorrido del mapa va en el sentido contrario al de la lista de puntos (así coincide con el sentido real de carrera)
    if MAP_REVERSE then
        for i = 1, math.floor(n / 2) do sp[i], sp[n + 1 - i] = sp[n + 1 - i], sp[i] end
    end
    local progress = intro.mapProgress or 0
    local upto = progress * (n - 1)
    local last = math.min(n, math.floor(upto) + 1)
    -- trazado completo, tenue
    for i = 2, n do segment(sp[i - 1], sp[i], rgbm(1, 1, 1, 0.22 * alpha), 6) end
    -- recorrido: halo + línea roja
    for i = 2, last do segment(sp[i - 1], sp[i], rgbm(ACCENT.r, ACCENT.g, ACCENT.b, 0.30 * alpha), 14) end
    for i = 2, last do segment(sp[i - 1], sp[i], rgbm(ACCENT.r, ACCENT.g, ACCENT.b, alpha), 6) end
    -- cabeza
    local i0 = math.min(n - 1, last)
    local frac = upto - math.floor(upto)
    local a0, b0 = sp[i0], sp[math.min(n, i0 + 1)]
    local head = vec2(a0.x + (b0.x - a0.x) * frac, a0.y + (b0.y - a0.y) * frac)
    local done = progress >= 0.999
    local pulse = 0.75 + 0.25 * math.sin(sim.currentSessionTime / 120)
    ui.drawCircleFilled(head, done and 11 or 20 * pulse, rgbm(1, 0.25, 0.2, 0.35 * alpha), 24)
    ui.drawCircleFilled(head, done and 7 or 9, rgbm(1, 1, 1, alpha), 18)
    -- línea de meta
    ui.drawCircleFilled(sp[1], 7, rgbm(1, 1, 1, alpha), 14)
end

local function drawStageFly(w, h, t, alpha)
    -- título editable
    ui.pushFont(ui.Font.Huge)
    local title = string.upper(trim(store.title))
    if title == "" then title = "CAMPEONATO" end
    local tw = ui.measureText(title).x
    local boxW = math.min(w * 0.9, tw + 80)
    local x0 = (w - boxW) * 0.5
    local y0 = h * 0.10
    ui.drawRectFilled(vec2(x0, y0), vec2(x0 + boxW, y0 + 70), rgbm(0.04, 0.04, 0.05, 0.80 * alpha), 6)
    ui.drawRectFilled(vec2(x0, y0 + 64), vec2(x0 + boxW * clamp01(t * 3), y0 + 70), rgbm(ACCENT.r, ACCENT.g, ACCENT.b, alpha))
    textCentered(w * 0.5, y0 + 14, fitText(title, boxW - 40), rgbm(1, 1, 1, alpha))
    ui.popFont()

    ui.pushFont(ui.Font.Title)
    local pulse = 0.65 + 0.35 * math.sin(sim.currentSessionTime / 220)
    textCentered(w * 0.5, h * 0.82, "SENTIDO DE CARRERA", rgbm(1, 1, 1, alpha * pulse))
    ui.popFont()
end

local function gridSide(g, ref)
    -- >= 0 si el auto se ve del lado derecho de la pantalla (la cámara mira hacia atrás: es el opuesto al lado de marcha)
    local s = intro.latSign and intro.latSign[g.idx]
    if not s then return 1 end
    return -s
end

-- Panel con la grilla completa: dos columnas escalonadas como en la parrilla real
-- (impares a la derecha, pares a la izquierda un poco más adelante; la pole abajo y los demás hacia arriba)
local function drawGridSummary(w, h, tauAll, alpha)
    local full = intro.gridList
    local total = #full
    if total == 0 then return end
    local pages = math.ceil(total / SUMMARY_PER_PAGE)
    local page = math.min(pages, math.floor(tauAll * pages) + 1)
    local tau = tauAll * pages - (page - 1)               -- avance (0..1) dentro de la página
    if page < pages then alpha = alpha * clamp01((1 - tau) / 0.12) end   -- sale antes de pasar a la siguiente
    local first = (page - 1) * SUMMARY_PER_PAGE
    local n = math.min(SUMMARY_PER_PAGE, total - first)
    local rows = math.ceil(n / 2)
    local stagger = 0.42
    local areaTop, areaH = h * 0.19, h * 0.70
    local step = math.min(areaH / (rows + stagger), 150)
    local cardH = math.min(104, step * 0.88)
    local cardW = math.min(500, w * 0.31)
    local blockH = (rows - 1) * step + stagger * step + cardH
    local topY = areaTop + (areaH - blockH) * 0.5
    local yBase = topY + stagger * step + (rows - 1) * step       -- fila de la pole / de la página (abajo)
    local gapX = math.min(60, w * 0.03)
    local xLeft = w * 0.5 - cardW - gapX * 0.5
    local xRight = w * 0.5 + gapX * 0.5
    if pages > 1 then
        ui.pushFont(ui.Font.Main)
        textCentered(w * 0.5, h * 0.155, string.format("%d / %d", page, pages), rgbm(0.8, 0.8, 0.82, alpha))
        ui.popFont()
    end
    for j = 1, n do
        local g = full[first + j]
        local row = math.ceil(j / 2)
        local odd = (j % 2 == 1)
        local x = odd and xRight or xLeft
        local y = yBase - (row - 1) * step - (odd and 0 or stagger * step)
        -- aparecen de a uno, del primero al último de la página
        local a = alpha * clamp01(tau * (n * 0.5 + 2) * 0.55 - (j - 1) * 0.18)
        if a > 0 then
            local slide = (1 - clamp01(a / math.max(alpha, 0.001))) * 24
            drawGridCard(x, y + slide, cardW, cardH, g, a)
        end
    end
end

local function drawStageGrid(w, h, t, alpha)
    local list = intro.gridList
    ui.pushFont(ui.Font.Huge)
    textCentered(w * 0.5, h * 0.105, "PARRILLA DE PARTIDA", rgbm(1, 1, 1, alpha))
    ui.popFont()
    if #list == 0 then
        ui.pushFont(ui.Font.Title)
        textCentered(w * 0.5, h * 0.45, "Sin pilotos en pista", rgbm(1, 1, 1, alpha))
        ui.popFont()
        return
    end
    local k, tau = currentCar(t)
    if k == 0 then return end
    if k > #list then
        drawGridSummary(w, h, tau, alpha)
        return
    end
    local g = list[k]
    -- la tarjeta entra y sale en cada auto
    local cardAlpha = alpha * clamp01(math.min(tau / 0.12, (1 - tau) / 0.12))
    local cardW = math.min(560, w * 0.36)
    local cardH = 104
    local y = h * 0.5 - cardH * 0.5
    local slide = (1 - clamp01(tau / 0.18)) * 50
    local onRight = gridSide(g, intro.gridRef) >= 0
    if onRight then
        drawGridCard(w - w * 0.04 - cardW + slide, y, cardW, cardH, g, cardAlpha)
    else
        drawGridCard(w * 0.04 - slide, y, cardW, cardH, g, cardAlpha)
    end
    -- contador discreto
    ui.pushFont(ui.Font.Main)
    textCentered(w * 0.5, h * 0.5 + 300, string.format("%d / %d", k, #list), rgbm(0.8, 0.8, 0.82, alpha))
    ui.popFont()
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
        local size = 30
        local yTxt = y + (rowH - size) * 0.5 - 2
        local posCol = leader and rgbm(1, 0.82, 0.2, a) or rgbm(1, 1, 1, a)
        local pts = tostring(r.pts)
        local ok1 = raceText(tostring(i), size, x + 16, yTxt, posCol)
        local ok2 = ok1 and raceText(pts, size, x + colW - 16, yTxt, rgbm(1, 0.82, 0.2, a), true)
        if ok1 and ok2 then
            ui.pushFont(ui.Font.Title)
            local ptsW = ui.measureText(pts).x
            textAt(x + 62, y + (rowH - ui.measureText(r.name).y) * 0.5, fitText(r.name, colW - 62 - ptsW - 40), rgbm(1, 1, 1, a))
            ui.popFont()
        else
            ui.pushFont(ui.Font.Title)
            textAt(x + 16, y + (rowH - ui.measureText(tostring(i)).y) * 0.5, tostring(i), posCol)
            local ptsW = ui.measureText(pts).x
            textAt(x + colW - ptsW - 14, y + (rowH - ui.measureText(pts).y) * 0.5, pts, rgbm(1, 0.82, 0.2, a))
            textAt(x + 62, y + (rowH - ui.measureText(r.name).y) * 0.5, fitText(r.name, colW - 62 - ptsW - 40), rgbm(1, 1, 1, a))
            ui.popFont()
        end
    end
end

-- ===== Trazo del recorrido en 3D, sobre el circuito real (sin dibujo previo: se va formando y queda al final) =====
local trail3dOk = true
function script.draw3D()
    if not (trail3dOk and intro.running and intro.path and intro.mapCam) then return end
    local e = elapsed()
    local stage = stageAt(e)
    if stage == 3 or stage == 4 then return end
    if stage == 2 and (e - intro.fly) > intro.trans then return end
    local ok, err = pcall(function()
        local pts = intro.path.pts
        local n = #pts
        local progress = intro.mapProgress or 0
        local upto = progress * (n - 1)
        local last = math.min(n, math.floor(upto) + 1)
        local dist = (intro.mapCam.pos - intro.path.center):length()
        local width = math.max(2, dist * 0.0035)
        local lift = vec3(0, 3, 0)
        local red = rgbm(ACCENT.r, ACCENT.g, ACCENT.b, 1)
        for i = 2, last do
            local a, b = pts[i - 1] + lift, pts[i] + lift
            local d = b - a
            local lat = vec3(d.z, 0, -d.x)
            local ll = lat:length()
            if ll > 1e-4 then
                lat = lat / ll
                for k = -2, 2 do render.debugLine(a + lat * (k * width * 0.5), b + lat * (k * width * 0.5), red) end
            end
        end
        if last >= 2 and not intro.driving then
            local i0 = math.min(n - 1, last)
            local frac = upto - math.floor(upto)
            local head = pts[i0] + (pts[math.min(n, i0 + 1)] - pts[i0]) * frac + lift
            render.debugSphere(head, width * 2.6, rgbm(1, 1, 1, 1))
        end
    end)
    if not ok then
        trail3dOk = false
        log("No se pudo dibujar el trazo 3D (" .. tostring(err) .. ")")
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
        local alpha, black
        if stage == 1 then
            -- mapa: entra desde negro y sale sin corte (la cámara baja a la grilla)
            alpha = clamp01(math.min(sinceStart / 0.8, untilEnd / 0.8))
            black = 1 - clamp01(sinceStart / 0.8)
        elseif stage == 2 then
            -- grilla: el trazo del mapa se desvanece mientras la cámara desciende; las tarjetas entran después
            alpha = clamp01(math.min((sinceStart - 1.4) / 0.8, untilEnd / 0.8))
            black = 1 - clamp01(untilEnd / 0.8)
        else
            alpha = clamp01(math.min(sinceStart / 0.8, untilEnd / 0.8))
            black = 1 - alpha
        end

        if stage == 1 then drawStageFly(w, h, t, alpha)
        elseif stage == 2 then drawStageGrid(w, h, t, alpha)
        else drawStageStand(w, h, t, alpha) end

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
        ui.text("RUBDRISTUDIO | LOCUTOR V0.7 REAL GRID (selección local)")
        if ui.button("JUANCA") then voiceStore.voice="JUANCA" end
        ui.sameLine()
        if ui.button("EMA") then voiceStore.voice="EMA" end
        ui.sameLine()
        if ui.button("Sin voz") then voiceStore.voice="OFF"; stopVoice(); intro.voicePlan=nil end
        ui.text("Locutor: "..voiceStore.voice.." | "..voiceStatus)
        ui.text("Volumen (0 a 1):")
        voiceStore.volume=ui.inputText("##voiceVolume",tostring(voiceStore.volume))
        if ui.button("Probar voz seleccionada") and not intro.running then
            local p=getVoicePlan(buildGrid(true),ui_state.title,false); stopVoice()
            if p then
                requestClip(p.vid,p.introText); pumpVoice()
                local c=clips[clipId(p.vid,p.introText)]
                if c then playVoice(c,'prueba') else voiceStatus='Preparando audio; vuelva a pulsar cuando esté listo' end
            end
        end
        ui.sameLine()
        if ui.button("Detener voz") then stopVoice(); intro.voicePlan=nil end
        local gp=getVoicePlan(buildGrid(true),ui_state.title,#parseStandings(ui_state.standings)>0)
        if gp then ui.text("Espera mínima: "..math.ceil(gp.total+INTRO_END_MARGIN+10).." s | Faltan "..gp.missing.." nombres") end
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
        if ui.button("Probar intro (TODOS)") then
            store.title = trim(ui_state.title)
            store.active = ui_state.active and 1 or 0
            store.standings = ui_state.standings
            testIntroForAll()
            notify("Campeonato", "Prueba de intro para todos en 3 segundos")
        end
        ui.sameLine()
        if ui.button("Probar intro (solo yo)") then
            store.title = trim(ui_state.title)
            store.standings = ui_state.standings
            intro.done = false
            startIntro(INTRO_DURATION + INTRO_END_MARGIN, true)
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
    introStartSeconds = config:get("CHAMPIONSHIP", "INTRO_START_SECONDS", introStartSeconds)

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
            -- anti-doble-click: algunos clientes disparan el callback dos veces y lo dejaban siempre ACTIVADA
            if uptime - lastToggleAt < 1.0 then return end
            lastToggleAt = uptime
            store.active = (store.active == 1) and 0 or 1
            ui_state.active = (store.active == 1)
            broadcastChampionship()
            log("Intro de campeonato: " .. (store.active == 1 and "ACTIVADA" or "DESACTIVADA"))
            notify("Campeonato", store.active == 1 and "✅ Intro ACTIVADA para esta fecha" or "⛔ Intro DESACTIVADA (fecha común)")
        end,
        adminFlag
    )

    -- Panel de edición (ventana) -- si esta versión de CSP no lo admite, queda solo el botón de activar/desactivar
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
