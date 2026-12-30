-- BEC Controller (Multi-Array Edition — Zero-Config Auto-Discovery)
-- Based on Armisael/nex5's gtnh-bec-controller v2
-- Supports 1 to 16+ Observation Arrays running different recipes concurrently:
--   * 1 shared Pending Subnet + 1 shared Input Subnet (unchanged from original)
--   * 1 shared Entangler + 1 shared Containment Field (bec_storage)
--   * 1 dedicated Maxwell Gate (bec_diode) built alongside each Observation Array
--   * 1 shared Nanite Subnet with an ME Toggle Bus Router (10 patterns "1".."10"
--     in a full-block Dual Interface + OC Adapter; live pattern input editing!)
--   * 100% Zero-Config Auto-Discovery (no arrays.cfg required when each Maxwell Gate is
--     built closest to its own Observation Array; cached in /home/data.cache and
--     auto-rescanned whenever you Matter-Manipulator paste a new Observation Array!)
--   * Optional /home/arrays.cfg override supported if you stack Maxwell Gates together
--     or use ProjectRed bundled redstone.
--   * Hybrid dynamic nanite allocation (up to 30,720 per array): exact live split for
--     T1-T7, Grade-of-Service (GoS) cascade + per-tier SRTF for stacked T8-T10!
-- Ctrl+Alt+C to exit.

local component = require("component")
local computer = require("computer")
local event = require("event")
local filesystem = require("filesystem")
local serialization = require("serialization")

local VERSION = "4.4.4-multi"
local SCRIPT_PATH = "/home/bec_controller.lua"
local SHRC_PATH = "/home/.shrc"
local CONFIG_PATH = "/home/config.cfg"
local ARRAYS_CONFIG_PATH = "/home/arrays.cfg"
local LOG_PATH = "/home/log.log"
local LOG_PATH_OLD = "/home/log.old"
local DATA_CACHE_PATH = "/home/data.cache"
local IONODE_ICON_URL = "https://raw.githubusercontent.com/Armisael5/gtnh-bec-controller/refs/heads/main/images/IONode_icon.png"

local MAX_LOG_SIZE = 512 * 1024
local MAX_RECENT_LINES = 30
local NANITE_TIER_COUNT = 10
local DEFAULT_MAX_NANITES_PER_ARRAY = 30720
local NANITE_CRAFT_TIMEOUT = 10
local NANITE_CRAFT_POLL_INTERVAL = 0.05
local DRIVE_MOVE_TIMEOUT = 1.5
local DRIVE_MOVE_RETRY_INTERVAL = 0.05
local TOGGLE_BUS_SETTLE_TIMEOUT = 1.5
local TOGGLE_BUS_EMPTY_SETTLE = 0.25
local TOGGLE_BUS_POLL_INTERVAL = 0.05
local PATTERN_EDIT_SETTLE = 0.15
local PROBE_RS_WAIT = 0.75
local PROBE_NODE_TIMEOUT = 2.0
local REDSTONE_PULSE_DURATION = 0.2
local TICK_INTERVAL = 0.25
local INPUT_SETTLE_TIME = 0.5
local NO_MATCH_RETRY_INTERVAL = 5
local NODE_STARTUP_TIMEOUT = 30
local TIER_SWAP_FAILURE_TIMEOUT = 30
local IO_PORT_SLOT = 7
local EXTRACTION_MARKER_SLOT = 12
local DIODE_WATER_SLOT = 19
local DIODE_WATER_FLUID = "water"
local DIODE_RECIPE_FILTER_SLOTS = { 1, 2, 3, 4 }

local TIER_DISPLAY_NAMES = {
  Carbon = "Carbon",
  Silver = "Silver",
  Gold = "Gold",
  Transcendent = "Transcendent",
  SixPhasedCopper = "Six-Phased Cu",
  WhiteDwarf = "White Dwarf",
  BlackDwarf = "Black Dwarf",
  Universium = "Universium",
  Eternity = "Eternity",
  MagMatter = "Magmatter",
}

local ENTANGLED_FLUID_NAMES = {
  ["molten.bedrockium"] = "entangled_bedrockium",
  ["molten.celestialtungsten"] = "entangled_celestialtungsten",
  ["molten.chromaticglass"] = "entangled_chromaticglass",
  ["molten.cosmicneutronium"] = "entangled_cosmicneutronium",
  ["molten.eternity"] = "entangled_eternity",
  ["molten.hypogen"] = "entangled_hypogen",
  ["molten.infinity"] = "entangled_infinity",
  ["molten.magmatter"] = "entangled_magmatter",
  ["molten.magnetohydrodynamicallyconstrainedstarmatter"] = "entangled_mhdcsm",
  ["molten.neutronium"] = "entangled_neutronium",
  ["molten.spacetime"] = "entangled_spacetime",
  ["molten.transcendentmetal"] = "entangled_transcendentmetal",
  ["molten.universium"] = "entangled_universium",
  ["phononmedium"] = "entangled_phononmedium",
  ["quarkgluonplasma"] = "entangled_quarkgluonplasma",
  ["spatialfluid"] = "entangled_space",
  ["dimensionallyshiftedsuperfluid"] = "entangled_dimshiftedsuperfluid",
  ["temporalfluid"] = "entangled_time",
  ["boundlesscosmicsolder"] = "entangled_cosmicsolder",
}

local CONFIG_DEFAULTS = {
  { "enableAutoStart", true },
  { "discordWebhookURL", "" },
  { "errorPingUserID", "" },
  { "onlySendErrors", false },
  { "pipelineMinTier", 8 }, -- Tiers >= this use GoS cascade + per-tier SRTF (no same-tier split); set 11 to split all, 1 to cascade all
}

local config = {}
for _, entry in ipairs(CONFIG_DEFAULTS) do config[entry[1]] = entry[2] end

local arraysConfig
local arrays = {} -- runtime array state objects
local maxNanitesPerArray = DEFAULT_MAX_NANITES_PER_ARRAY

local dispatcher = {
  state = "IDLE", -- IDLE, SETTLING, WAITING_CONDENSATE, STARTING, HALTED
  phase = "Starting up",
  activeArray = nil,
  settleUntil = nil,
  lastSettledCount = nil,
  lastMatchError = nil,
  needsDriveReturn = false,
  lastInputPoll = 0,
  haltReason = nil,
}

-- Component helpers

local function firstComponent(componentType)
  for address in component.list(componentType, true) do
    return address, component.proxy(address)
  end
end

local function addresses(componentType)
  local list = {}
  for address in component.list(componentType, true) do table.insert(list, address) end
  table.sort(list)
  return list
end

local function resolveAddress(prefix, componentType, label)
  if type(prefix) ~= "string" or prefix == "" then
    return nil, (label or componentType) .. " address is missing in " .. ARRAYS_CONFIG_PATH
  end
  local matches = {}
  for address in component.list(componentType, true) do
    if address:sub(1, #prefix) == prefix then
      table.insert(matches, address)
    end
  end
  if #matches == 1 then return matches[1] end
  if #matches == 0 then
    return nil, string.format("could not find %s (%s) matching '%s'", label or componentType, componentType, prefix)
  end
  return nil, string.format("ambiguous %s prefix '%s' matched %d components", label or componentType, prefix, #matches)
end

-- check() returns true when done, false plus a reason to give up, or nil to keep waiting.
local function poll(timeout, interval, check)
  local deadline = computer.uptime() + timeout
  while true do
    local done, err = check()
    if done then return true end
    if err then return false, err end
    if computer.uptime() >= deadline then return false end
    os.sleep(interval)
  end
end

local function stripFormatting(text)
  return (text:gsub("\194\167.", ""):gsub("\167.", ""))
end

local function padRight(str, width)
  str = tostring(str or "")
  if #str > width then return str:sub(1, width) end
  return str .. string.rep(" ", width - #str)
end

-- Logging and screen

local LEVEL = { DEBUG = 1, INFO = 2, WARN = 3, ERROR = 4 }
local LEVEL_NAMES = { "DEBUG", "INFO", "WARN", "ERROR" }

local logFile = io.open(LOG_PATH, "a")
if not logFile then
  print("FATAL: could not open " .. LOG_PATH)
  os.exit(1)
end
local logFileBytes = filesystem.size(LOG_PATH) or 0
local recentLines = {}
local timeOffset
local lastRenderUptime = 0
local renderDirty = true
local liveRenderOnLog = true

local gpu
do
  local gpuAddress, gpuProxy = firstComponent("gpu")
  local screenAddress, screen = firstComponent("screen")
  if gpuAddress then
    gpu = gpuProxy
    if screenAddress then
      pcall(gpu.bind, screenAddress)
      pcall(screen.turnOn)
    end
  end
end

local function clearScreen()
  local ok, w, h = pcall(gpu.getResolution)
  if not ok then return end
  pcall(gpu.setBackground, 0x000000)
  pcall(gpu.setForeground, 0xFFFFFF)
  pcall(gpu.fill, 1, 1, w, h, " ")
  return w, h
end

local function countArraysByState(targetState)
  local n = 0
  for _, arr in ipairs(arrays) do
    if arr.state == targetState then n = n + 1 end
  end
  return n
end

local function render(force)
  if not gpu then return end
  local now = computer.uptime()
  if not force and not renderDirty and (now - lastRenderUptime) < 0.5 then return end
  renderDirty = false
  lastRenderUptime = now

  local w, h = clearScreen()
  if not w then return end

  pcall(gpu.setForeground, 0x66CCFF)
  local header = string.format("BEC Controller v%s  |  Arrays: %d (%d craft, %d wait, %d idle)",
    VERSION, #arrays, countArraysByState("CRAFTING") + countArraysByState("STARTING"), countArraysByState("WAITING_CONDENSATE"), countArraysByState("IDLE"))
  pcall(gpu.set, 2, 1, header:sub(1, math.max(0, w - 2)))
  pcall(gpu.setForeground, 0xFFFFFF)

  local dispText = "Dispatcher: " .. dispatcher.phase
  if dispatcher.needsDriveReturn then dispText = dispText .. " [Queued Drive Return]" end
  pcall(gpu.set, 2, 2, dispText:sub(1, math.max(0, w - 2)))
  pcall(gpu.set, 2, 3, string.rep("-", math.max(0, w - 2)))

  local row = 4
  for _, arr in ipairs(arrays) do
    if row >= h - 3 then break end
    local recipeStr = arr.recipe and (arr.recipe.name .. " x" .. tostring(arr.recipe.outputCount)) or (arr.resumed and "Resumed" or "-")
    local tierStr = arr.currentTier and (arr.currentTier .. " (" .. tostring(arr.providedNanites or 0) .. ")") or "-"
    local progStr = arr.progressPercent and (tostring(arr.progressPercent) .. "%") or "-"
    local stateColor = 0xFFFFFF
    if arr.state == "CRAFTING" then stateColor = 0x66FF99
    elseif arr.state == "WAITING_CONDENSATE" or arr.state == "STARTING" then stateColor = 0xFFCC66
    elseif arr.state == "ERROR" then stateColor = 0xFF6666
    elseif arr.state == "IDLE" then stateColor = 0xAAAAAA end

    local stateLabel = arr.state == "WAITING_CONDENSATE" and "WAIT_COND" or arr.state
    local line = string.format("%s | %s | %s | %s | %s",
      padRight(arr.name, 9),
      padRight(stateLabel, 10),
      padRight(recipeStr, 40),
      padRight(tierStr, 22),
      progStr
    )
    pcall(gpu.setForeground, stateColor)
    pcall(gpu.set, 2, row, line:sub(1, math.max(0, w - 2)))
    row = row + 1
  end

  pcall(gpu.setForeground, 0xFFFFFF)
  pcall(gpu.set, 2, row, string.rep("_", math.max(0, w - 2)))
  row = row + 1

  local availableRows = math.max(0, h - row + 1)
  local first = math.max(1, #recentLines - availableRows + 1)
  for i = first, #recentLines do
    pcall(gpu.set, 2, row + i - first, recentLines[i]:sub(1, math.max(0, w - 2)))
  end
end

local function setDispatcherPhase(phase)
  dispatcher.phase = phase
  renderDirty = true
  render(true)
end

local function formatUptime(uptime)
  local total = math.floor(uptime)
  local days = math.floor(total / 86400)
  local clock = string.format("%02d:%02d:%02d", math.floor(total % 86400 / 3600), math.floor(total % 3600 / 60), total % 60)
  return days > 0 and (days .. "d " .. clock) or clock
end

local function timestamp()
  local t = computer.uptime() + (timeOffset or 0)
  local millis = string.format(".%03d", math.floor(t % 1 * 1000))
  return (timeOffset and os.date("%Y-%m-%d %H:%M:%S", math.floor(t)) or formatUptime(t)) .. millis
end

local function rotateLogIfNeeded()
  if logFileBytes < MAX_LOG_SIZE then return end
  pcall(logFile.close, logFile)
  pcall(filesystem.remove, LOG_PATH_OLD)
  pcall(filesystem.rename, LOG_PATH, LOG_PATH_OLD)
  logFile = assert(io.open(LOG_PATH, "a"))
  logFileBytes = 0
end

local function log(level, message)
  message = tostring(message)
  local line = "[" .. timestamp() .. "] [" .. LEVEL_NAMES[level] .. "] " .. message .. "\n"
  if pcall(logFile.write, logFile, line) then
    pcall(logFile.flush, logFile)
    logFileBytes = logFileBytes + #line
    rotateLogIfNeeded()
  end
  if level >= LEVEL.INFO then
    table.insert(recentLines, level == LEVEL.INFO and message or ("[" .. LEVEL_NAMES[level] .. "] " .. message))
    while #recentLines > MAX_RECENT_LINES do table.remove(recentLines, 1) end
    renderDirty = true
    if liveRenderOnLog then render(true) end
  end
end

local function syncRealTime()
  local tmpPath = "/tmp/bec_controller_time.tmp"
  local file = io.open(tmpPath, "w")
  if file then file:close() end
  local ok, millis = pcall(filesystem.lastModified, tmpPath)
  pcall(filesystem.remove, tmpPath)
  if not file or not ok or not millis then
    log(LEVEL.WARN, "couldn't sync real time - log timestamps will use uptime.")
    return
  end
  local epoch = math.floor(millis / 1000)
  timeOffset = epoch - computer.uptime()
  log(LEVEL.DEBUG, "Time synced: " .. os.date("%Y-%m-%d %H:%M:%S", epoch))
end

-- Networking and Discord

local function httpRequest(url, postData, headers)
  local address, internet = firstComponent("internet")
  if not address then return nil, "no Internet Card found" end
  local requestOk, handle = pcall(internet.request, url, postData, headers)
  if not requestOk or not handle then return nil, "request failed: " .. tostring(handle) end

  local chunks, attempts = {}, 0
  while true do
    local ok, chunk = pcall(handle.read)
    if ok and not chunk then
      pcall(handle.close)
      return table.concat(chunks)
    elseif ok then
      table.insert(chunks, chunk)
    else
      attempts = attempts + 1
      if attempts > 50 then
        pcall(handle.close)
        return nil, "timed out: " .. tostring(chunk)
      end
      os.sleep(0.1)
    end
  end
end

local function jsonEscape(text)
  local escapes = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
  return (text:gsub('[%c"\\]', function(c) return escapes[c] or string.format("\\u%04x", c:byte()) end))
end

local function sendDiscordMessage(content, isError)
  if config.discordWebhookURL == "" then return end
  if not isError and config.onlySendErrors then return end
  local finalContent = content
  if isError and config.errorPingUserID ~= "" then
    finalContent = content .. " <@" .. config.errorPingUserID .. ">"
  end
  local body = '{"content":"' .. jsonEscape(finalContent) .. '","username":"BEC Controller","avatar_url":"' .. IONODE_ICON_URL .. '"}'
  local ok, err = httpRequest(config.discordWebhookURL, body, { ["Content-Type"] = "application/json" })
  if not ok then log(LEVEL.WARN, "Discord webhook failed: " .. tostring(err)) end
end

local function fatalError(message)
  log(LEVEL.ERROR, message)
  setDispatcherPhase("FATAL: " .. message)
  sendDiscordMessage("FATAL: " .. message, true)
  while true do os.sleep(5) end
end

local function isInterrupted(err)
  return tostring(err):find("interrupted", 1, true) ~= nil
end

-- Persistent cache

local dataCache

local function getCachedSection(key)
  if not dataCache then
    dataCache = {}
    local file = io.open(DATA_CACHE_PATH, "r")
    if file then
      local ok, value = pcall(serialization.unserialize, file:read("*a"))
      file:close()
      if ok and type(value) == "table" then
        dataCache = value
      else
        log(LEVEL.WARN, DATA_CACHE_PATH .. " is unreadable - rescanning.")
      end
    end
  end
  return dataCache[key]
end

local function saveCachedSection(key, value)
  getCachedSection(key)
  dataCache[key] = value
  local ok, err = pcall(function()
    local file = assert(io.open(DATA_CACHE_PATH, "w"))
    file:write(serialization.serialize(dataCache))
    file:close()
  end)
  if not ok then log(LEVEL.WARN, "couldn't write " .. DATA_CACHE_PATH .. ": " .. tostring(err)) end
end

-- Redstone helpers (Toggle Buses & Input Drive Return)

local function setRedstoneOutput(rsAddress, side, color, enabled)
  local rs = component.proxy(rsAddress)
  if color ~= nil then
    if side == nil then return false, "naniteSide is required when naniteColor (bundled) is set" end
    local ok, err = pcall(rs.setBundledOutput, side, color, enabled and 255 or 0)
    if not ok then return false, tostring(err) end
    return true
  end
  local level = enabled and 15 or 0
  if side ~= nil then
    local ok, err = pcall(rs.setOutput, side, level)
    if not ok then return false, tostring(err) end
    return true
  end
  local levels = {}
  for s = 0, 5 do levels[s] = level end
  local ok, err = pcall(rs.setOutput, levels)
  if not ok then return false, tostring(err) end
  return true
end

local currentOpenNaniteBus = nil

local function closeAllNaniteBuses(exceptArr)
  for _, arr in ipairs(arrays) do
    if arr ~= exceptArr and arr.naniteRedstone then
      setRedstoneOutput(arr.naniteRedstone, arr.naniteSide, arr.naniteColor, false)
    end
  end
  if not exceptArr then currentOpenNaniteBus = nil end
end

local function performShutdown()
  log(LEVEL.WARN, "Interrupted - closing Toggle Buses and exiting.")
  pcall(closeAllNaniteBuses)
  pcall(logFile.close, logFile)
  if gpu then clearScreen() end
  os.exit(0)
end

-- Nanite Routing Subnet & Extraction Transposer

local function routingItems()
  local proxy = component.proxy(arraysConfig.naniteRoutingInterface)
  local ok, items = pcall(proxy.getItemsInNetwork)
  if not ok or not items then return nil, "could not read Nanite Routing Subnet items" end
  return items
end

local function routingItemCount()
  local items, err = routingItems()
  if not items then return nil, err end
  local total = 0
  for _, item in ipairs(items) do total = total + (item.size or 0) end
  return total
end

local function scanExtractionTransposer()
  for address in component.list("transposer", true) do
    local transposer = component.proxy(address)
    local ioSides, fallbackSides = {}, {}
    local markerSide = nil
    for side = 0, 5 do
      local ok, size = pcall(transposer.getInventorySize, side)
      if ok and size and size > 0 then
        local nameOk, invName = pcall(transposer.getInventoryName, side)
        local isIoPort = (size == 12) or (nameOk and type(invName) == "string" and invName:lower():find("ioport", 1, true) ~= nil)
        if isIoPort then
          table.insert(ioSides, side)
          local markerOk, marker = pcall(transposer.getStackInSlot, side, EXTRACTION_MARKER_SLOT)
          if markerOk and marker then markerSide = side end
        else
          table.insert(fallbackSides, side)
        end
      end
    end
    if not markerSide then
      for _, side in ipairs(fallbackSides) do
        local markerOk, marker = pcall(transposer.getStackInSlot, side, EXTRACTION_MARKER_SLOT)
        if markerOk and marker then markerSide = side end
      end
    end
    if markerSide then
      local otherSide
      for _, side in ipairs(ioSides) do
        if side ~= markerSide then
          local cOk, cell = pcall(transposer.getStackInSlot, side, IO_PORT_SLOT)
          if cOk and cell then
            otherSide = side
            break
          elseif not otherSide then
            otherSide = side
          end
        end
      end
      if not otherSide then
        for _, side in ipairs(fallbackSides) do
          if side ~= markerSide then otherSide = side end
        end
      end
      if otherSide then
        return { address = address, markerSide = markerSide, otherSide = otherSide }
      end
    end
  end
end

local extraction
local extractionFromFile = false

local function getExtraction(forceRescan)
  if not forceRescan and not extraction then
    local cached = getCachedSection("extraction")
    if type(cached) == "table" and cached.address and component.list("transposer", true)[cached.address] then
      extraction, extractionFromFile = cached, true
      log(LEVEL.DEBUG, "Loaded extraction transposer from " .. DATA_CACHE_PATH .. ".")
    end
  end
  if forceRescan or not extraction then
    log(LEVEL.DEBUG, "Scanning transposers...")
    extraction, extractionFromFile = scanExtractionTransposer(), false
    if extraction then saveCachedSection("extraction", extraction) end
  end
  return extraction
end

local function moveCell(fromSide, toSide)
  local transposer = component.proxy(extraction.address)
  local ok, err = poll(DRIVE_MOVE_TIMEOUT, DRIVE_MOVE_RETRY_INTERVAL, function()
    local transferOk, moved = pcall(transposer.transferItem, fromSide, toSide, 1, IO_PORT_SLOT, 1)
    if not transferOk then return false, tostring(moved) end
    return moved == 1
  end)
  if ok then return true end
  return false, err or ("no cell in slot " .. IO_PORT_SLOT .. " on side " .. fromSide)
end

local function extractNanitesRaw()
  local ok, err = moveCell(extraction.otherSide, extraction.markerSide)
  if not ok then return false, "move to extraction port: " .. err end
  ok, err = moveCell(extraction.markerSide, extraction.otherSide)
  if not ok then return false, "move back to resting port: " .. err end
  return true
end

local function findExtractionCell()
  if not getExtraction() then
    return "could not find the nanite extraction transposer (slot " .. EXTRACTION_MARKER_SLOT .. " dummy)"
  end
  local transposer = component.proxy(extraction.address)
  for _, side in ipairs({ extraction.otherSide, extraction.markerSide }) do
    local ok, stack = pcall(transposer.getStackInSlot, side, IO_PORT_SLOT)
    if ok and stack then return nil, side end
  end
  return "no extraction cell found"
end

local function verifyExtractionCell()
  local err, side = findExtractionCell()
  if err and extractionFromFile then
    log(LEVEL.DEBUG, "Cached extraction transposer failed the cell check (" .. err .. ") - rescanning.")
    getExtraction(true)
    err, side = findExtractionCell()
  end
  if err then fatalError(err .. " at startup") end
  if side ~= extraction.otherSide then
    local ok, moveErr = moveCell(side, extraction.otherSide)
    if not ok then fatalError("returning extraction cell at startup: " .. moveErr) end
    log(LEVEL.DEBUG, "Returned extraction cell to its resting port.")
  end
end

-- Opens ONLY arr's Nanite Toggle Bus, waits for ad-hoc Routing Subnet merge.
local function openNaniteBus(arr, expectNonEmpty)
  if currentOpenNaniteBus == arr then
    if expectNonEmpty then
      poll(TOGGLE_BUS_SETTLE_TIMEOUT, TOGGLE_BUS_POLL_INTERVAL, function()
        local count = routingItemCount()
        return count and count > 0
      end)
    end
    return true
  end

  closeAllNaniteBuses(arr)
  local ok, err = setRedstoneOutput(arr.naniteRedstone, arr.naniteSide, arr.naniteColor, true)
  if not ok then return false, "failed to open Toggle Bus for " .. arr.name .. ": " .. tostring(err) end
  currentOpenNaniteBus = arr

  if expectNonEmpty then
    poll(TOGGLE_BUS_SETTLE_TIMEOUT, TOGGLE_BUS_POLL_INTERVAL, function()
      local count = routingItemCount()
      return count and count > 0
    end)
  else
    os.sleep(TOGGLE_BUS_EMPTY_SETTLE)
  end
  return true
end

local function closeNaniteBus(arr)
  setRedstoneOutput(arr.naniteRedstone, arr.naniteSide, arr.naniteColor, false)
  if currentOpenNaniteBus == arr then currentOpenNaniteBus = nil end
end

-- Extracts nanites from a single Observation Array. If keepOpen is true, leaves its Toggle Bus ON.
local function extractNanitesForArray(arr, keepOpen, forceExpectItems)
  local expectItems = forceExpectItems or (arr.providedNanites or 0) > 0 or arr.providedTier ~= nil
  local ok, err = openNaniteBus(arr, expectItems)
  if not ok then return false, err end

  local count = routingItemCount()
  if count == nil or count > 0 or expectItems then
    for attempt = 1, 2 do
      local exOk, exErr = extractNanitesRaw()
      if not exOk then
        if not keepOpen then closeNaniteBus(arr) end
        return false, exErr
      end
      local after = routingItemCount()
      if after == 0 then break end
      if attempt == 2 and after and after > 0 then
        if not keepOpen then closeNaniteBus(arr) end
        return false, string.format("%s still has %d nanites after extraction", arr.name, after)
      end
      os.sleep(0.1)
    end
  end

  local oldTier = arr.providedTier
  local oldLent = arr.lentItems
  arr.providedTier = nil
  arr.providedNanites = 0
  arr.lentItems = nil
  arr.lentEstimated = nil
  arr.currentTier = nil
  if oldLent then
    for _, other in ipairs(arrays) do
      if other.markerDeferredKey and (oldLent[other.markerDeferredKey] or 0) > 0 then
        other.markerDeferredKey = nil
        other.markerWarned = nil
      end
    end
  end
  if not keepOpen then closeNaniteBus(arr) end
  return true, oldTier, oldLent
end

-- Shared Input Subnet & Recipe identification

local function inputItems()
  local proxy = component.proxy(arraysConfig.inputInterface)
  local ok, items = pcall(proxy.getItemsInNetwork)
  if not ok or not items then return nil, "could not read Input Subnet items" end
  return items
end

local function inputItemCount()
  local items, err = inputItems()
  if not items then return nil, err end
  local total = 0
  for _, item in ipairs(items) do total = total + (item.size or 0) end
  return total
end

local function isFluidEntry(entry)
  return entry.amount ~= nil and entry.damage == nil
end

local function itemKey(entry)
  return entry.name .. ":" .. tostring(entry.damage)
end

local function compactPatternEntries(entries)
  local compact = {}
  for key, entry in pairs(entries or {}) do
    compact[key] = { name = entry.name, damage = entry.damage, size = entry.size, amount = entry.amount, label = entry.label }
  end
  return compact
end

local naniteDualInterfaceAddr
local naniteSlots = {} -- [tier] = { slot, outputSize, outputKey, inputs = { { index, name, damage, label, key, currentSize, isMarker } } }

local function scanRecipePatterns()
  local patterns = {}
  for address in component.list("fluid_interface", true) do
    if address ~= naniteDualInterfaceAddr then
      local proxy = component.proxy(address)
      for slot = 1, 36 do
        local ok, pattern = pcall(proxy.getInterfacePattern, slot)
        if ok and pattern and pattern.inputs then
          table.insert(patterns, { inputs = compactPatternEntries(pattern.inputs), outputs = compactPatternEntries(pattern.outputs) })
        end
      end
    end
  end
  return patterns
end

local recipePatterns

local function getRecipePatterns(forceRescan)
  if not forceRescan and not recipePatterns then
    local cached = getCachedSection("patterns")
    if type(cached) == "table" then
      recipePatterns = cached
      log(LEVEL.DEBUG, "Loaded " .. #recipePatterns .. " pattern(s) from " .. DATA_CACHE_PATH .. ".")
    end
  end
  if forceRescan or not recipePatterns then
    log(LEVEL.DEBUG, (recipePatterns and "Refreshing" or "Caching") .. " recipe patterns...")
    recipePatterns = scanRecipePatterns()
    log(LEVEL.DEBUG, "Cached " .. #recipePatterns .. " pattern(s).")
    saveCachedSection("patterns", recipePatterns)
  end
  return recipePatterns
end

local function patternCopies(pattern, stock)
  local required = {}
  for _, ingredient in pairs(pattern.inputs) do
    if not isFluidEntry(ingredient) then
      required[itemKey(ingredient)] = (required[itemKey(ingredient)] or 0) + ingredient.size
    end
  end
  for key in pairs(stock) do
    if not required[key] then return nil end
  end
  local copies
  for key, size in pairs(required) do
    copies = math.min(copies or math.huge, math.floor((stock[key] or 0) / size))
  end
  return copies and copies > 0 and copies or nil
end

local function entangledFluidName(plainName)
  return ENTANGLED_FLUID_NAMES[plainName]
end

-- Returns: recipe, err, isFatalMatchError
local function tryIdentifyRecipe()
  local items, err = inputItems()
  if not items then return nil, err, false end
  if #items == 0 then return nil, nil, false end

  local stock = {}
  for _, item in ipairs(items) do stock[itemKey(item)] = (stock[itemKey(item)] or 0) + item.size end

  local function findMatch(patterns)
    for _, pattern in ipairs(patterns) do
      local copies = patternCopies(pattern, stock)
      if copies then return pattern, copies end
    end
  end

  local matched, copies = findMatch(getRecipePatterns(false))
  if not matched then matched, copies = findMatch(getRecipePatterns(true)) end
  if not matched then
    local described = {}
    for key, amount in pairs(stock) do table.insert(described, key .. " x" .. amount) end
    return nil, "Input Subnet has items but no recipe pattern matches (possible mixed recipe): " .. table.concat(described, ", "), "retry"
  end

  local output = matched.outputs and matched.outputs[1]
  local recipe = {
    copies = copies,
    name = stripFormatting(output and output.label or "?"),
    outputCount = copies * (output and output.size or 1),
    fluids = {},
  }
  for _, ingredient in pairs(matched.inputs) do
    if isFluidEntry(ingredient) then
      local entangled = entangledFluidName(ingredient.name)
      if not entangled then
        return nil, "no known Entangled fluid for '" .. tostring(ingredient.name) .. "' - add it to ENTANGLED_FLUID_NAMES", true
      end
      table.insert(recipe.fluids, {
        plainName = ingredient.name,
        entangledName = entangled,
        amountPerCopy = ingredient.amount,
      })
    end
  end
  if #recipe.fluids > #DIODE_RECIPE_FILTER_SLOTS then
    return nil, recipe.name .. " needs " .. #recipe.fluids .. " Entangled fluids (max " .. #DIODE_RECIPE_FILTER_SLOTS .. ")", true
  end
  return recipe, nil, false
end

local function splitParallels(totalCopies, nodeAddresses)
  local nodesUsed = math.min(totalCopies, #nodeAddresses)
  local base, remainder = math.floor(totalCopies / nodesUsed), totalCopies % nodesUsed
  local assignments = {}
  for i = 1, nodesUsed do
    table.insert(assignments, { address = nodeAddresses[i], count = base + (i <= remainder and 1 or 0) })
  end
  return assignments
end

local function pulseRedstoneReturnDrives()
  local ok, err = setRedstoneOutput(arraysConfig.inputRedstone, arraysConfig.inputReturnSide, nil, true)
  if not ok then return false, "drive-return high failed: " .. tostring(err) end
  os.sleep(REDSTONE_PULSE_DURATION)
  ok, err = setRedstoneOutput(arraysConfig.inputRedstone, arraysConfig.inputReturnSide, nil, false)
  if not ok then return false, "drive-return low failed: " .. tostring(err) end
  log(LEVEL.DEBUG, "Drive-return pulse sent.")
  return true
end

-- Condensate & Per-Array Maxwell Gates (bec_diode)

local function getArrayNeededCondensate(arr)
  local needed = {}
  if arr.recipe and arr.recipe.fluids then
    for _, fluid in ipairs(arr.recipe.fluids) do
      needed[fluid.entangledName] = (needed[fluid.entangledName] or 0) + (fluid.amountPerCopy * arr.recipe.copies)
    end
    return needed
  end
  if arr.assignments then
    for _, a in ipairs(arr.assignments) do
      local node = component.proxy(a.address)
      local workOk, hasWork = pcall(node.hasWork)
      if workOk and hasWork then
        local reqOk, req = pcall(node.getRequiredCondensate)
        local consOk, cons = pcall(node.getConsumedCondensate)
        if reqOk and type(req) == "table" then
          cons = (consOk and type(cons) == "table") and cons or {}
          for fluidName, reqAmt in pairs(req) do
            local rem = math.max(0, reqAmt - (cons[fluidName] or 0))
            if rem > 0 then
              needed[fluidName] = (needed[fluidName] or 0) + rem
            end
          end
        end
      end
    end
  end
  return needed
end

local function computeReservedCondensate(excludeArray)
  local reserved = {}
  for _, arr in ipairs(arrays) do
    -- Only actively CRAFTING arrays (whose Diode is open) reserve condensate in bec_storage.
    -- Arrays parked in WAITING_CONDENSATE keep 0 nanites & closed Diodes so they never block ready recipes.
    if arr ~= excludeArray and arr.state == "CRAFTING" and arr.assignments then
      for _, a in ipairs(arr.assignments) do
        local node = component.proxy(a.address)
        local workOk, hasWork = pcall(node.hasWork)
        if workOk and hasWork then
          local reqOk, req = pcall(node.getRequiredCondensate)
          local consOk, cons = pcall(node.getConsumedCondensate)
          if reqOk and type(req) == "table" then
            cons = (consOk and type(cons) == "table") and cons or {}
            for fluidName, reqAmt in pairs(req) do
              local rem = math.max(0, reqAmt - (cons[fluidName] or 0))
              if rem > 0 then
                reserved[fluidName] = (reserved[fluidName] or 0) + rem
              end
            end
          end
        end
      end
    end
  end
  return reserved
end

local function condensateGateOpenForArray(storage, arr)
  local ok, condensate = pcall(storage.getStoredCondensate)
  if not ok or not condensate then return false end
  local reserved = computeReservedCondensate(arr)
  local needed = getArrayNeededCondensate(arr)
  for fluidName, reqAmt in pairs(needed) do
    local available = (condensate[fluidName] or 0) - (reserved[fluidName] or 0)
    if available < reqAmt then return false end
  end
  return true
end

local function initializeDiodeWaterFilter(arr)
  local diode = component.proxy(arr.diode)
  local ok, err = pcall(diode.setCondensateFilterAt, DIODE_WATER_SLOT, DIODE_WATER_FLUID)
  if not ok then fatalError(arr.name .. " could not set Diode water filter: " .. tostring(err)) end
  ok, err = pcall(diode.setWorkAllowed, true)
  if not ok then fatalError(arr.name .. " could not turn on bec_diode: " .. tostring(err)) end
  log(LEVEL.DEBUG, arr.name .. " Diode initialized (slot " .. DIODE_WATER_SLOT .. " = water).")
end

local function setDiodeRecipeFilters(arr, fluidNames)
  local diode = component.proxy(arr.diode)
  for i, slot in ipairs(DIODE_RECIPE_FILTER_SLOTS) do
    local ok, err = pcall(diode.setCondensateFilterAt, slot, fluidNames[i])
    if not ok then return false, "setting " .. arr.name .. " Diode filter slot " .. slot .. ": " .. tostring(err) end
  end
  return true
end

local function setDiodeFiltersForRecipe(arr, recipe)
  local names = {}
  for _, fluid in ipairs(recipe.fluids) do table.insert(names, fluid.entangledName) end
  return setDiodeRecipeFilters(arr, names)
end

local function setDiodeFiltersFromNodes(arr, assignments)
  local required, names = {}, {}
  for _, a in ipairs(assignments) do
    local ok, condensate = pcall(component.proxy(a.address).getRequiredCondensate)
    for fluidName in pairs(ok and condensate or {}) do
      if not required[fluidName] then
        required[fluidName] = true
        table.insert(names, fluidName)
      end
    end
  end
  if #names > #DIODE_RECIPE_FILTER_SLOTS then
    return false, arr.name .. " resumed nodes require " .. #names .. " fluids (max " .. #DIODE_RECIPE_FILTER_SLOTS .. ")"
  end
  return setDiodeRecipeFilters(arr, names)
end

-- Dynamic Nanite Manager (10 shared patterns "1".."10", Blocking OFF, unit chunks)

local nanitePatterns = {}
local naniteControllerAddr

local function getNaniteController()
  if naniteControllerAddr and component.list("me_controller", true)[naniteControllerAddr] then
    return naniteControllerAddr, component.proxy(naniteControllerAddr)
  end
  naniteControllerAddr = nil
  local fallbackAddr, fallbackProxy = nil, nil
  for address in component.list("me_controller", true) do
    local proxy = component.proxy(address)
    if not fallbackAddr then fallbackAddr, fallbackProxy = address, proxy end
    local ok, craftables = pcall(proxy.getCraftables, { label = "1" })
    if ok and craftables and craftables[1] then
      naniteControllerAddr = address
      return address, proxy
    end
  end
  if fallbackAddr then return fallbackAddr, fallbackProxy end
end

local function nanitePattern(tier)
  if nanitePatterns[tier] then return nanitePatterns[tier] end
  local address, controller = getNaniteController()
  if not address then return nil, "could not find the nanite subnet's ME controller" end
  local ok, craftables = pcall(controller.getCraftables, { label = tostring(tier) })
  if not ok then return nil, tostring(craftables) end
  if not craftables or not craftables[1] then return nil, 'no nanite pattern with output labelled "' .. tier .. '"' end
  local stackOk, stack = pcall(craftables[1].getStack)
  if not stackOk or type(stack) ~= "table" or type(stack.size) ~= "number" or stack.size < 1 then
    return nil, 'could not read the output of the nanite pattern labelled "' .. tier .. '"'
  end
  nanitePatterns[tier] = {
    craftable = craftables[1],
    outputPerCraft = stack.size,
    itemName = stack.name,
    itemDamage = stack.damage,
  }
  return nanitePatterns[tier]
end

local function getMachineCoords(address)
  local proxy = component.proxy(address)
  if not proxy or not proxy.getCoordinates then return nil end
  local ok, a, b, c = pcall(proxy.getCoordinates)
  if not ok then return nil end
  if type(a) == "number" and type(b) == "number" and type(c) == "number" then
    return a, b, c
  end
  if type(a) == "table" then
    local x = a.x or a[1]
    local y = a.y or a[2]
    local z = a.z or a[3]
    if type(x) == "number" and type(y) == "number" and type(z) == "number" then
      return x, y, z
    end
  end
end

local function closeAllRedstonesRaw()
  local zeros = { [0] = 0, [1] = 0, [2] = 0, [3] = 0, [4] = 0, [5] = 0 }
  for addr in component.list("redstone", true) do
    pcall(component.proxy(addr).setOutput, zeros)
  end
  currentOpenNaniteBus = nil
end

local function startNaniteCraftJob(tier, amount)
  local job, reason
  for _ = 1, 2 do
    local pattern, err = nanitePattern(tier)
    if not pattern then return nil, err end
    local ok, result, resultReason = pcall(pattern.craftable.request, amount)
    if ok and result then
      job = result
      log(LEVEL.DEBUG, string.format('Requested %d of nanite pattern "%d" (%d per chunk).', amount, tier, pattern.outputPerCraft))
      break
    end
    reason = ok and resultReason or result
    nanitePatterns[tier] = nil
  end
  if not job then return nil, "nanite request failed: " .. tostring(reason) end
  return job
end

local function isPipelinedTier(tier)
  return type(tier) == "number" and tier >= (tonumber(config.pipelineMinTier) or 8)
end

-- Auto-discovers the 10-pattern Nanite Dual Interface (via OC Adapter) so we can read each
-- pattern's exact inputs and dynamically edit input counts via setInterfacePatternInput().
local function scanNaniteDualInterface()
  local bestAddr, bestSlots, bestCount, scannedCount = nil, nil, 0, 0
  for address in component.list("fluid_interface", true) do
    scannedCount = scannedCount + 1
    local proxy = component.proxy(address)
    local found, count = {}, 0
    for slot = 1, 36 do
      local ok, pattern = pcall(proxy.getInterfacePattern, slot)
      if ok and pattern and pattern.outputs and pattern.outputs[1] and pattern.inputs then
        local out = pattern.outputs[1]
        local lbl = stripFormatting(tostring(out.label or "")):match("^%s*(%d+)%s*$")
        local tier = lbl and tonumber(lbl)
        if tier and tier >= 1 and tier <= NANITE_TIER_COUNT and not found[tier] then
          local inputs = {}
          local maxIdx = 0
          for idx, inp in pairs(pattern.inputs) do
            if type(idx) == "number" and idx > maxIdx then maxIdx = idx end
          end
          for idx = 1, maxIdx do
            local inp = pattern.inputs[idx]
            if inp and not isFluidEntry(inp) then
              table.insert(inputs, {
                index = idx,
                name = inp.name,
                damage = inp.damage,
                label = inp.label,
                key = itemKey(inp),
                currentSize = inp.size or 1,
                isMarker = false,
              })
            end
          end
          if #inputs > 0 then
            local outKey = itemKey(out)
            -- For mixed-tier lower patterns (e.g. 1x T4 + Xx T6 -> 1x "4"), pin the lower-tier
            -- marker input at 1 and only scale the higher-tier filler input(s)!
            if #inputs > 1 and not isPipelinedTier(tier) then
              local marked = false
              for _, inp in ipairs(inputs) do
                if inp.key == outKey then
                  inp.isMarker = true
                  marked = true
                  break
                end
              end
              if not marked then
                local ones, gtOnes = {}, 0
                for _, inp in ipairs(inputs) do
                  if inp.currentSize == 1 then table.insert(ones, inp) else gtOnes = gtOnes + 1 end
                end
                if #ones == 1 and gtOnes > 0 then ones[1].isMarker = true end
              end
            end
            found[tier] = {
              slot = slot,
              outputSize = out.size or 1,
              outputKey = outKey,
              inputs = inputs,
            }
            count = count + 1
          end
        end
      end
    end
    if count > bestCount then
      bestAddr, bestSlots, bestCount = address, found, count
    end
  end

  if not bestAddr or not bestSlots[1] then
    fatalError(string.format("Could not find the 10-pattern Nanite Dual Interface (scanned %d fluid_interface(s)). Place an OC Adapter touching the full-block Dual Interface holding patterns labelled '1'..'10'.", scannedCount))
  end
  naniteDualInterfaceAddr = bestAddr
  naniteSlots = bestSlots
  log(LEVEL.INFO, string.format("Found Nanite Dual Interface %s with %d tier pattern(s).", bestAddr:sub(1, 6), bestCount))
  for t = 1, NANITE_TIER_COUNT do
    local s = naniteSlots[t]
    if s then
      local desc = {}
      for _, inp in ipairs(s.inputs) do
        table.insert(desc, (inp.label or inp.key) .. (inp.isMarker and " [marker=1]" or " [dynamic]"))
      end
      log(LEVEL.DEBUG, string.format("  T%d (slot %d): %s", t, s.slot, table.concat(desc, " + ")))
    end
  end
end

local function applyPatternInputSizes(tier, sizesByIndex)
  local slotInfo = naniteSlots[tier]
  if not slotInfo then return false, "no pattern slot info for T" .. tostring(tier) end
  local proxy = component.proxy(naniteDualInterfaceAddr)
  local changed = false
  for _, inp in ipairs(slotInfo.inputs) do
    local target = inp.isMarker and 1 or math.max(1, math.floor(sizesByIndex[inp.index] or 1))
    if inp.currentSize ~= target then
      local itemTable = {
        type = "item",
        size = target,
        name = inp.name,
        damage = inp.damage,
        label = inp.label,
      }
      local ok, err = pcall(proxy.setInterfacePatternInput, slotInfo.slot, inp.index, itemTable, "item")
      if not ok then
        return false, string.format("setInterfacePatternInput(T%d slot %d idx %d -> %d): %s", tier, slotInfo.slot, inp.index, target, tostring(err))
      end
      inp.currentSize = target
      changed = true
    end
  end
  if changed then
    nanitePatterns[tier] = nil
    os.sleep(PATTERN_EDIT_SETTLE)
  end
  return true, nil, changed
end

local function getSubnetStockMap()
  local address, controller = getNaniteController()
  if not address then return nil, "could not find the nanite subnet's ME controller" end
  local ok, items = pcall(controller.getItemsInNetwork)
  if not ok or not items then return nil, "could not read Nanite Subnet items" end
  local stock = {}
  for _, item in ipairs(items) do
    if item.name and item.damage ~= nil then
      local k = itemKey(item)
      stock[k] = (stock[k] or 0) + (item.size or 0)
    end
  end
  return stock
end

local function getTotalOwnedMap(subnetMap)
  local total = {}
  for k, v in pairs(subnetMap) do total[k] = v end
  for _, a in ipairs(arrays) do
    if a.lentItems then
      for k, v in pairs(a.lentItems) do
        total[k] = (total[k] or 0) + v
      end
    end
  end
  return total
end

local function waitForCraftJob(job, timeout)
  local shortage = false
  local ok, err = poll(timeout, NANITE_CRAFT_POLL_INTERVAL, function()
    local doneOk, done = pcall(job.isDone)
    if doneOk and done then return true end
    local canceledOk, canceled = pcall(job.isCanceled)
    if canceledOk and canceled then
      shortage = true
      local _, _, failReason = pcall(job.hasFailed)
      if type(failReason) == "string" and failReason:find("^request failed") then return false, "nanite " .. failReason end
      return false, "nanite crafting was canceled"
    end
  end)
  if ok then return true, nil, false end
  return false, err or ("nanite crafting not done after " .. timeout .. "s"), shortage
end

local function requestNanitesExact(tier, amount)
  local job, err = startNaniteCraftJob(tier, amount)
  if not job then return false, err, true end
  return waitForCraftJob(job, NANITE_CRAFT_TIMEOUT)
end

local function requestOneNanitePattern(tier)
  local slotInfo = naniteSlots[tier]
  if not slotInfo then return false, "no nanite slot info for T" .. tostring(tier), false end
  return requestNanitesExact(tier, slotInfo.outputSize)
end

local function clearPipelineDeferrals()
  for _, a in ipairs(arrays) do
    a.pipelineDeferred = false
  end
end

local function remainingWork(arr)
  local addr = arr.referenceAddress or (arr.assignments and arr.assignments[1] and arr.assignments[1].address)
  if not addr then return math.huge end
  local node = component.proxy(addr)
  local pOk, prog = pcall(node.getWorkProgress)
  local mOk, maxProg = pcall(node.getWorkMaxProgress)
  local parOk, par = pcall(node.getParallelRecipesInProgress)
  if pOk and mOk and prog and maxProg and maxProg > 0 then
    local rem = math.max(0, maxProg - prog)
    local mult = (parOk and par and par > 0) and par or 1
    return rem * mult
  end
  return math.huge
end

-- Computes the exact input sizes for a non-pipelined tier (T1-T7) given live totalOwned stock.
-- Keeps marker inputs pinned at 1 and divides each bulk input evenly across all active
-- non-pipelined arrays using that exact bulk item (capped at maxNanitesPerArray = 30,720 per array!).
local function computeSplitPlan(tier, targetArr, totalMap, includeTarget)
  local slotInfo = naniteSlots[tier]
  if not slotInfo then return nil, "no pattern for T" .. tostring(tier) end

  local markerCount = 0
  local bulks = {}
  for _, inp in ipairs(slotInfo.inputs) do
    if inp.isMarker then markerCount = markerCount + 1 else table.insert(bulks, inp) end
  end

  local sizes = {}
  local lent = {}
  local maxBulkBudget = math.max(1, maxNanitesPerArray - markerCount)
  local totalNanites = 0

  for _, inp in ipairs(slotInfo.inputs) do
    if inp.isMarker then
      sizes[inp.index] = 1
      lent[inp.key] = (lent[inp.key] or 0) + 1
      totalNanites = totalNanites + 1
    end
  end

  local remainingBudget = maxBulkBudget
  for bIdx, inp in ipairs(bulks) do
    -- Count how many active non-pipelined crafting arrays use this exact bulk item
    local k = 0
    local seenTarget = false
    for _, a in ipairs(arrays) do
      local t = (a == targetArr and includeTarget) and tier or a.providedTier
      if a.state == "CRAFTING" and t and not isPipelinedTier(t) then
        local s = naniteSlots[t]
        if s then
          for _, otherInp in ipairs(s.inputs) do
            if not otherInp.isMarker and otherInp.key == inp.key then
              k = k + 1
              if a == targetArr then seenTarget = true end
              break
            end
          end
        end
      end
    end
    if includeTarget and not seenTarget then k = k + 1 end
    k = math.max(1, k)

    local totalStock = totalMap[inp.key] or 0
    local fairShare = math.floor(totalStock / k)
    local capHere = (bIdx == #bulks) and remainingBudget or math.max(1, math.floor(remainingBudget / (#bulks - bIdx + 1)))
    local alloc = math.min(capHere, fairShare)
    if alloc < 1 then
      return nil, string.format("not enough %s in Nanite Subnet (%d total for %d arrays)", inp.label or inp.key, totalStock, k)
    end
    sizes[inp.index] = alloc
    lent[inp.key] = (lent[inp.key] or 0) + alloc
    totalNanites = totalNanites + alloc
    remainingBudget = math.max(0, remainingBudget - alloc)
  end

  return sizes, lent, totalNanites
end

-- Helper: returns true if `arr`'s current lentItems differs meaningfully from `desiredLent`.
local function allocationDiffers(curLent, desiredLent)
  if not curLent then return true end
  for k, v in pairs(desiredLent) do
    if (curLent[k] or 0) ~= v then return true end
  end
  for k, v in pairs(curLent) do
    if (desiredLent[k] or 0) ~= v then return true end
  end
  return false
end

-- Pushes an exact edited pattern plan into `arr` (assumes Toggle Bus is open or opens it).
local function pushPlannedPattern(arr, tier, sizes, lent, totalNanites, tierName, busAlreadyOpen)
  local editOk, editErr, patternChanged = applyPatternInputSizes(tier, sizes)
  if not editOk then
    if busAlreadyOpen then closeNaniteBus(arr) end
    return false, editErr
  end
  if not busAlreadyOpen then
    local openOk, openErr = openNaniteBus(arr, false)
    if not openOk then return false, openErr end
  end
  local reqOk, reqErr = requestOneNanitePattern(tier)
  -- Low-TPS safety retry: AE2 can take a couple extra ticks to refresh an edited pattern
  if not reqOk and patternChanged then
    log(LEVEL.DEBUG, string.format("Retrying T%d craft after pattern edit (AE2 refresh)...", tier))
    os.sleep(0.25)
    nanitePatterns[tier] = nil
    reqOk, reqErr = requestOneNanitePattern(tier)
  end
  local actualCount = routingItemCount()
  closeNaniteBus(arr)
  if not reqOk then return false, reqErr end

  arr.providedTier = tier
  arr.lentItems = lent
  arr.lentEstimated = nil
  arr.providedNanites = (actualCount and actualCount > 0) and actualCount or totalNanites
  arr.currentTier = tierName or ("T" .. tostring(tier))
  arr.pipelineDeferred = false
  arr.markerDeferredKey = nil
  arr.markerWarned = nil
  arr.swapFailureSeconds = 0
  renderDirty = true
  return true
end

-- Reallocates all active non-pipelined arrays sharing any key in `affectedKeys` to their exact
-- fair share: shrinks over-allocated arrays first, then grows under-allocated arrays!
local function syncSharedSplitPools(affectedKeys, skipArr, extraArr, extraTier)
  local subnetMap, err = getSubnetStockMap()
  if not subnetMap then return false, err end
  local totalMap = getTotalOwnedMap(subnetMap)

  local peers = {}
  for _, a in ipairs(arrays) do
    if a ~= skipArr and a.state == "CRAFTING" and a.providedTier and not isPipelinedTier(a.providedTier) then
      local s = naniteSlots[a.providedTier]
      local touches = false
      if s then
        for _, inp in ipairs(s.inputs) do
          if not inp.isMarker and affectedKeys[inp.key] then
            touches = true
            break
          end
        end
      end
      if touches then table.insert(peers, a) end
    end
  end
  if #peers == 0 then return true end

  -- Compute desired exact allocation for each peer (accounting for extraArr if it's about to join)
  local plans = {}
  for _, p in ipairs(peers) do
    local slotInfo = naniteSlots[p.providedTier]
    local markerCount, bulks = 0, {}
    for _, inp in ipairs(slotInfo.inputs) do
      if inp.isMarker then markerCount = markerCount + 1 else table.insert(bulks, inp) end
    end
    local sizes, lent, totalN = {}, {}, 0
    for _, inp in ipairs(slotInfo.inputs) do
      if inp.isMarker then
        sizes[inp.index] = 1
        lent[inp.key] = (lent[inp.key] or 0) + 1
        totalN = totalN + 1
      end
    end
    local remBudget = math.max(1, maxNanitesPerArray - markerCount)
    local okPlan = true
    for bIdx, inp in ipairs(bulks) do
      local k = 0
      for _, other in ipairs(arrays) do
        local ot = (other == extraArr) and extraTier or other.providedTier
        if (other == extraArr or other.state == "CRAFTING") and ot and not isPipelinedTier(ot) then
          local os = naniteSlots[ot]
          if os then
            for _, oInp in ipairs(os.inputs) do
              if not oInp.isMarker and oInp.key == inp.key then k = k + 1; break end
            end
          end
        end
      end
      k = math.max(1, k)
      local capHere = (bIdx == #bulks) and remBudget or math.max(1, math.floor(remBudget / (#bulks - bIdx + 1)))
      local alloc = math.min(capHere, math.floor((totalMap[inp.key] or 0) / k))
      if alloc < 1 then okPlan = false; break end
      sizes[inp.index] = alloc
      lent[inp.key] = (lent[inp.key] or 0) + alloc
      totalN = totalN + alloc
      remBudget = math.max(0, remBudget - alloc)
    end
    if okPlan and allocationDiffers(p.lentItems, lent) then
      local curTotal = p.providedNanites or 0
      table.insert(plans, { arr = p, tier = p.providedTier, sizes = sizes, lent = lent, total = totalN, shrinking = totalN < curTotal })
    end
  end

  -- Pass 1: Shrink over-allocated peers first so freed nanites return to the subnet
  -- Pass 2: Grow under-allocated peers up to their exact new fair share
  for _, wantShrink in ipairs({ true, false }) do
    for _, plan in ipairs(plans) do
      if plan.shrinking == wantShrink then
        local p = plan.arr
        local oldName = p.currentTier
        log(LEVEL.DEBUG, string.format("Reallocating %s (T%d: %d -> %d nanites).", p.name, plan.tier, p.providedNanites or 0, plan.total))
        local exOk, exErr = extractNanitesForArray(p, true)
        if not exOk then
          log(LEVEL.WARN, "reallocate extract on " .. p.name .. " failed: " .. tostring(exErr))
        else
          local pOk, pErr = pushPlannedPattern(p, plan.tier, plan.sizes, plan.lent, plan.total, oldName, true)
          if not pOk then
            log(LEVEL.WARN, "reallocate insert on " .. p.name .. " failed: " .. tostring(pErr))
          end
        end
      end
    end
  end
  return true
end

-- Compatibility wrapper called when an array finishes or leaves a non-pipelined tier
local function topUpArraysOnTier(freedTier, skipArr)
  if not freedTier then return end
  local slotInfo = naniteSlots[freedTier]
  if not slotInfo then return end
  local keys = {}
  for _, inp in ipairs(slotInfo.inputs) do
    if not inp.isMarker then keys[inp.key] = true end
  end
  if next(keys) then
    syncSharedSplitPools(keys, skipArr, nil, nil)
  end
end

-- Maps each pipelined nanite item key to its native tier (e.g. Universium=8, Eternity=9, Magmatter=10).
local function buildPipelinedNativeTiers()
  local minP = tonumber(config.pipelineMinTier) or 8
  local native = {}
  local allInputKeys = {}
  for t = minP, NANITE_TIER_COUNT do
    local s = naniteSlots[t]
    if s then
      for _, inp in ipairs(s.inputs) do allInputKeys[inp.key] = true end
    end
  end
  -- Primary: exact match against each tier pattern's renamed output item key
  for t = minP, NANITE_TIER_COUNT do
    local s = naniteSlots[t]
    if s and s.outputKey and allInputKeys[s.outputKey] then
      native[s.outputKey] = t
    end
  end
  -- Fallback: any remaining input key gets the highest pipelined tier pattern that includes it
  for t = minP, NANITE_TIER_COUNT do
    local s = naniteSlots[t]
    if s then
      for _, inp in ipairs(s.inputs) do
        if not native[inp.key] then
          local maxT = t
          for t2 = t + 1, NANITE_TIER_COUNT do
            local s2 = naniteSlots[t2]
            if s2 then
              for _, inp2 in ipairs(s2.inputs) do
                if inp2.key == inp.key then maxT = t2; break end
              end
            end
          end
          native[inp.key] = maxT
        end
      end
    end
  end
  return native
end

-- Grade-of-Service (GoS) Cascade + Per-Tier SRTF Scheduler for stacked endgame tiers (T8-T10):
--   1. Within each active pipelined tier (T8, T9, T10), elects 1 SRTF winner (lowest remaining
--      work, with 2% hysteresis) and defers same-tier contenders cleanly.
--   2. Across different active pipelined tiers, lets T8, T9, and T10 run concurrently:
--      - Reserves 1 of each pattern input in descending tier order (AE2 never allows size 0).
--      - Pass A (Native Match): fills each active tier from its own native nanites first,
--        keeping higher-tier nanites free in the subnet whenever total stock > 30,720.
--      - Pass B (GoS Cascade Spill): spills unused/excess higher-tier nanites downward to the
--        highest active tier below them (M -> T10 -> T9 -> T8; E -> T9 -> T8), capped at 30,720.
--   3. Executes in 2 deadlock-free passes (extract only changed/losing arrays, then push in
--      descending tier order) so unaffected tiers never pause.
local function reconcilePipelinedTiers(triggerArr)
  local minP = tonumber(config.pipelineMinTier) or 8

  -- If any pipelined array resumed with estimated item breakdown, extract it once for exact ground truth
  for _, a in ipairs(arrays) do
    if a.lentEstimated and isPipelinedTier(a.providedTier) then
      local exOk, exErr = extractNanitesForArray(a, false)
      if not exOk then
        log(LEVEL.WARN, "GoS resume-sync extract on " .. a.name .. " failed: " .. tostring(exErr))
      end
    end
  end

  local subnetMap, stockErr = getSubnetStockMap()
  if not subnetMap then return false, stockErr end

  -- 1. Collect contenders per pipelined tier & elect 1 SRTF winner per tier
  local contendersByTier = {}
  local hasAnyPipelined = false
  for _, a in ipairs(arrays) do
    local wt = (a.state == "CRAFTING") and (a.desiredTier or a.providedTier) or nil
    if isPipelinedTier(wt) then
      hasAnyPipelined = true
      contendersByTier[wt] = contendersByTier[wt] or {}
      table.insert(contendersByTier[wt], a)
    elseif isPipelinedTier(a.providedTier) then
      hasAnyPipelined = true
    end
  end
  if not hasAnyPipelined then return true end

  local winners = {}
  local loserReason = {}
  for t = minP, NANITE_TIER_COUNT do
    local list = contendersByTier[t]
    if list and #list > 0 then
      local bestArr, bestWork = nil, math.huge
      local incumbent, incWork = nil, math.huge
      for _, a in ipairs(list) do
        local w = remainingWork(a)
        if w < bestWork then bestArr, bestWork = a, w end
        if a.providedTier == t then incumbent, incWork = a, w end
      end
      local win = bestArr
      if incumbent and incWork <= bestWork * 1.02 then
        win = incumbent
      end
      winners[t] = win
      for _, a in ipairs(list) do
        if a ~= win then
          loserReason[a] = { tier = t, reason = "same_tier" }
        end
      end
    end
  end

  -- 2. Compute total pipelined pool (live subnet + all currently held pipelined arrays)
  local avail = {}
  for k, v in pairs(subnetMap) do avail[k] = v end
  for _, a in ipairs(arrays) do
    if isPipelinedTier(a.providedTier) and a.lentItems then
      for k, v in pairs(a.lentItems) do
        avail[k] = (avail[k] or 0) + v
      end
    end
  end
  local totalPool = {}
  for k, v in pairs(avail) do totalPool[k] = v end

  local nativeTier = buildPipelinedNativeTiers()

  -- 3. Reserve slot-minimum 1 for each pattern input in descending tier order (T10 -> T8)
  local activePlans = {}
  local triggerMissingErr = nil
  for t = NANITE_TIER_COUNT, minP, -1 do
    local win = winners[t]
    local slotInfo = win and naniteSlots[t] or nil
    if win and slotInfo then
      local canReserve = true
      local missingInp = nil
      for _, inp in ipairs(slotInfo.inputs) do
        if (avail[inp.key] or 0) < 1 then
          canReserve = false
          missingInp = inp
          break
        end
      end
      if canReserve then
        local sizes = {}
        for _, inp in ipairs(slotInfo.inputs) do
          sizes[inp.index] = 1
          avail[inp.key] = (avail[inp.key] or 0) - 1
        end
        activePlans[t] = {
          arr = win,
          tier = t,
          sizes = sizes,
          remBudget = math.max(0, maxNanitesPerArray - #slotInfo.inputs),
          needsPush = false,
        }
      else
        if (totalPool[missingInp.key] or 0) < 1 then
          local msg = string.format("missing %s in Nanite Subnet for T%d", missingInp.label or missingInp.key, t)
          if win == triggerArr then
            triggerMissingErr = msg
          else
            log(LEVEL.WARN, string.format("[%s] %s", win.name, msg))
          end
        else
          loserReason[win] = { tier = t, reason = "stock" }
        end
      end
    end
  end

  -- 4a. Pass A (Native Match): fill each active tier from its own native nanites first
  for t = minP, NANITE_TIER_COUNT do
    local plan = activePlans[t]
    if plan and plan.remBudget > 0 then
      local slotInfo = naniteSlots[t]
      for _, inp in ipairs(slotInfo.inputs) do
        if nativeTier[inp.key] == t and plan.remBudget > 0 then
          local stock = avail[inp.key] or 0
          if stock > 0 then
            local add = math.min(plan.remBudget, stock)
            plan.sizes[inp.index] = plan.sizes[inp.index] + add
            plan.remBudget = plan.remBudget - add
            avail[inp.key] = stock - add
          end
        end
      end
    end
  end

  -- 4b. Pass B (GoS Cascade Spill): spill unused/excess higher-tier nanites downward
  for nt = minP + 1, NANITE_TIER_COUNT do
    for t = nt - 1, minP, -1 do
      local plan = activePlans[t]
      if plan and plan.remBudget > 0 then
        local slotInfo = naniteSlots[t]
        for _, inp in ipairs(slotInfo.inputs) do
          if nativeTier[inp.key] == nt and plan.remBudget > 0 then
            local stock = avail[inp.key] or 0
            if stock > 0 then
              local add = math.min(plan.remBudget, stock)
              plan.sizes[inp.index] = plan.sizes[inp.index] + add
              plan.remBudget = plan.remBudget - add
              avail[inp.key] = stock - add
            end
          end
        end
      end
    end
  end

  -- Finalize lent/total per active plan and detect which arrays actually need changing
  local activeWinnerByArr = {}
  local anyExtractOrPush = false
  for t = minP, NANITE_TIER_COUNT do
    local plan = activePlans[t]
    if plan then
      local lent, totalN = {}, 0
      for _, inp in ipairs(naniteSlots[t].inputs) do
        local sz = plan.sizes[inp.index]
        lent[inp.key] = (lent[inp.key] or 0) + sz
        totalN = totalN + sz
      end
      plan.lent = lent
      plan.total = totalN
      local a = plan.arr
      activeWinnerByArr[a] = plan
      if a.providedTier ~= t or allocationDiffers(a.lentItems, lent) then
        plan.needsPush = true
        anyExtractOrPush = true
      end
    end
  end

  -- 5. Execution Pass 1: Extract losing/preempted pipelined arrays & any changed winners
  for _, a in ipairs(arrays) do
    local plan = activeWinnerByArr[a]
    if not plan then
      if isPipelinedTier(a.providedTier) then
        local oldT = a.providedTier
        local exOk, exErr = extractNanitesForArray(a, false)
        if not exOk then
          log(LEVEL.WARN, "GoS cascade extract on " .. a.name .. " failed: " .. tostring(exErr))
          if a == triggerArr then return false, exErr end
        elseif loserReason[a] then
          log(LEVEL.INFO, string.format("[%s] Yielded T%d (GoS/SRTF scheduling).", a.name, oldT))
        end
      end
      local lr = loserReason[a]
      if lr then
        a.currentTier = "Wait T" .. tostring(lr.tier)
        a.pipelineDeferred = lr.reason
        a.swapFailureSeconds = 0
        renderDirty = true
      end
    elseif plan.needsPush and a.providedTier ~= nil then
      local exOk, exErr = extractNanitesForArray(a, false)
      if not exOk then
        log(LEVEL.WARN, "GoS cascade rebalance extract on " .. a.name .. " failed: " .. tostring(exErr))
        if a == triggerArr then return false, exErr end
        plan.needsPush = false
      end
    end
  end

  if not anyExtractOrPush then
    if triggerMissingErr then return false, triggerMissingErr end
    return true
  end

  -- 6. Execution Pass 2: Read live subnet stock and push winners in descending tier order
  local liveStock, liveErr = getSubnetStockMap()
  if not liveStock then return false, liveErr end

  local triggerPushErr = nil
  for t = NANITE_TIER_COUNT, minP, -1 do
    local plan = activePlans[t]
    if plan and plan.needsPush then
      local slotInfo = naniteSlots[t]
      local sizes, lent, totalN = {}, {}, 0
      local canPush = true
      local shortageKey = nil
      for _, inp in ipairs(slotInfo.inputs) do
        local live = liveStock[inp.key] or 0
        if live < 1 then
          canPush = false
          shortageKey = inp.label or inp.key
          break
        end
        local sz = math.min(plan.sizes[inp.index], live)
        sizes[inp.index] = sz
        lent[inp.key] = (lent[inp.key] or 0) + sz
        totalN = totalN + sz
      end
      if not canPush then
        local msg = string.format("missing %s in Nanite Subnet for T%d after extract", tostring(shortageKey), t)
        if plan.arr == triggerArr then triggerPushErr = msg else log(LEVEL.WARN, "[" .. plan.arr.name .. "] " .. msg) end
      else
        local display = plan.arr.desiredTierName or ("T" .. tostring(t))
        local pOk, pErr = pushPlannedPattern(plan.arr, t, sizes, lent, totalN, display, false)
        if not pOk then
          if plan.arr == triggerArr then triggerPushErr = pErr else log(LEVEL.WARN, "GoS cascade push on " .. plan.arr.name .. " failed: " .. tostring(pErr)) end
        else
          for k, v in pairs(lent) do
            liveStock[k] = math.max(0, (liveStock[k] or 0) - v)
          end
          log(LEVEL.DEBUG, string.format("%s supplied T%d (%s, %d nanites, GoS cascade).", plan.arr.name, t, plan.arr.currentTier, plan.arr.providedNanites))
        end
      end
    end
  end

  if triggerPushErr then return false, triggerPushErr end
  if triggerMissingErr then return false, triggerMissingErr end
  return true
end

-- Supplies `required` ({ tier, name }) to `arr` using exact dynamic pattern input editing:
--   * Tiers < pipelineMinTier (default T1-T7): exact `min(30720, floor(total / k))` per array,
--     keeping lower-tier marker inputs pinned at 1 and reallocating peers automatically.
--   * Tiers >= pipelineMinTier (default T8-T10): Grade-of-Service (GoS) Cascade + per-tier SRTF
--     (1 SRTF winner per tier; T8/T9/T10 run concurrently, higher-tier nanites cascade down).
local function supplyNanitesForArray(arr, required)
  local tier = required.tier
  if type(tier) ~= "number" or tier < 1 or tier > NANITE_TIER_COUNT then
    return false, "unrecognized tier index " .. tostring(tier)
  end
  local slotInfo = naniteSlots[tier]
  if not slotInfo then return false, "no nanite pattern found in Nanite Dual Interface for T" .. tostring(tier) end

  local pipelined = isPipelinedTier(tier)
  local tierDisplay = required.name and (TIER_DISPLAY_NAMES[required.name] or required.name) or ("T" .. tostring(tier))
  arr.desiredTier = tier
  arr.desiredTierName = tierDisplay

  -- Fast zero-overhead skip if already politely deferred to a higher-priority pipelined peer
  if pipelined and arr.providedTier == nil and arr.pipelineDeferred then
    local stillBlocked = false
    if arr.pipelineDeferred == "stock" then
      for _, peer in ipairs(arrays) do
        if peer ~= arr and peer.state == "CRAFTING" and isPipelinedTier(peer.providedTier) and peer.providedTier > tier then
          stillBlocked = true
          break
        end
      end
    else
      local myWork = remainingWork(arr)
      for _, peer in ipairs(arrays) do
        if peer ~= arr and peer.state == "CRAFTING" and peer.providedTier == tier then
          if remainingWork(peer) <= myWork * 1.02 then
            stillBlocked = true
            break
          end
        end
      end
    end
    if stillBlocked then
      arr.swapFailureSeconds = 0
      return true
    end
    arr.pipelineDeferred = false
  end

  -- Fast zero-overhead skip if politely waiting for a scarce lower-tier marker nanite
  if not pipelined and arr.providedTier == nil and arr.markerDeferredKey then
    local markerHeldByPeer = false
    for _, peer in ipairs(arrays) do
      if peer ~= arr and peer.lentItems and (peer.lentItems[arr.markerDeferredKey] or 0) > 0 then
        markerHeldByPeer = true
        break
      end
    end
    if markerHeldByPeer then
      arr.swapFailureSeconds = 0
      return true
    end
    arr.markerDeferredKey = nil
    arr.markerWarned = nil
  end

  local oldTier = arr.providedTier

  if pipelined then
    -- If leaving a non-pipelined tier, extract it cleanly first so those lower nanites return
    if oldTier ~= nil and not isPipelinedTier(oldTier) then
      local ok, err = extractNanitesForArray(arr, false)
      if not ok then return false, "extract old tier: " .. tostring(err) end
    elseif oldTier ~= nil and oldTier ~= tier then
      clearPipelineDeferrals()
    end

    local ok, err = reconcilePipelinedTiers(arr)
    if oldTier and oldTier ~= tier and not isPipelinedTier(oldTier) then
      topUpArraysOnTier(oldTier, arr)
    end
    return ok, err
  end

  -- Non-pipelined tiers (T1-T7): exact dynamic allocation (`min(30720, floor(total / k))`, markers stay 1!)
  local busOpen = false
  if oldTier ~= nil then
    local ok, err = extractNanitesForArray(arr, true)
    if not ok then return false, "extract old tier: " .. tostring(err) end
    busOpen = true
    if isPipelinedTier(oldTier) then
      clearPipelineDeferrals()
    end
  end

  local subnetMap, stockErr = getSubnetStockMap()
  if not subnetMap then
    if busOpen then closeNaniteBus(arr) end
    return false, stockErr
  end

  local totalMap = getTotalOwnedMap(subnetMap)

  -- Graceful fallback when not enough lower-tier marker nanites exist for all arrays concurrently
  for _, inp in ipairs(slotInfo.inputs) do
    if inp.isMarker and (subnetMap[inp.key] or 0) < 1 then
      local owned = totalMap[inp.key] or 0
      if owned > 0 then
        if busOpen then closeNaniteBus(arr) end
        if not arr.markerWarned then
          local needMore = math.max(1, #arrays - owned)
          log(LEVEL.WARN, string.format("Only %d T%d nanites in subnet - need %d more nanites to run all %d arrays concurrently",
            owned, tier, needMore, #arrays))
          arr.markerWarned = true
        end
        arr.currentTier = "Wait T" .. tostring(tier)
        arr.markerDeferredKey = inp.key
        arr.swapFailureSeconds = 0
        renderDirty = true
        if oldTier and oldTier ~= tier then
          if isPipelinedTier(oldTier) then
            clearPipelineDeferrals()
            reconcilePipelinedTiers(nil)
          else
            topUpArraysOnTier(oldTier, arr)
          end
        end
        return true
      else
        if busOpen then closeNaniteBus(arr) end
        return false, string.format("missing %s (T%d marker) in Nanite Subnet", inp.label or inp.key, tier)
      end
    end
  end

  local sizes, lent, totalN = computeSplitPlan(tier, arr, totalMap, true)
  if not sizes then
    if busOpen then closeNaniteBus(arr) end
    return false, lent
  end

  -- Check whether subnet currently has enough without shrinking peers (e.g. >30,720 total stock!)
  local needRebalance = false
  local affectedKeys = {}
  for _, inp in ipairs(slotInfo.inputs) do
    local reqAmt = sizes[inp.index]
    if not inp.isMarker then affectedKeys[inp.key] = true end
    if (subnetMap[inp.key] or 0) < reqAmt then
      needRebalance = true
    end
  end

  if needRebalance then
    if busOpen then
      closeNaniteBus(arr)
      busOpen = false
    end
    syncSharedSplitPools(affectedKeys, arr, arr, tier)
    -- Re-check subnet stock after peers shrunk to their exact fair share
    subnetMap, stockErr = getSubnetStockMap()
    if not subnetMap then return false, stockErr end
    for _, inp in ipairs(slotInfo.inputs) do
      local avail = subnetMap[inp.key] or 0
      if avail < 1 then
        return false, string.format("not enough %s in Nanite Subnet for T%d after rebalance", inp.label or inp.key, tier)
      end
      if sizes[inp.index] > avail then
        local diff = sizes[inp.index] - avail
        sizes[inp.index] = avail
        lent[inp.key] = math.max(0, (lent[inp.key] or 0) - diff)
        totalN = totalN - diff
      end
    end
  end

  local pOk, pErr = pushPlannedPattern(arr, tier, sizes, lent, totalN, tierDisplay, busOpen)
  if not pOk then return false, pErr end
  log(LEVEL.DEBUG, string.format("%s supplied T%d (%s, %d nanites).", arr.name, tier, arr.currentTier, arr.providedNanites))

  -- If we returned an old tier, cascade freed pipelined nanites or evenly grow split peers
  if oldTier and oldTier ~= tier then
    if isPipelinedTier(oldTier) then
      clearPipelineDeferrals()
      reconcilePipelinedTiers(nil)
    else
      topUpArraysOnTier(oldTier, arr)
    end
  end
  return true
end

-- IONode helpers

local function activeNodes(assignments)
  local list = {}
  for _, a in ipairs(assignments) do
    local ok, hasWork = pcall(component.proxy(a.address).hasWork)
    if ok and hasWork then table.insert(list, a.address) end
  end
  return list
end

local function progressFraction(node)
  local progressOk, progress = pcall(node.getWorkProgress)
  local maxOk, maxProgress = pcall(node.getWorkMaxProgress)
  if progressOk and maxOk and progress and maxProgress and maxProgress ~= 0 then return progress / maxProgress end
end

local function electReference(nodeAddresses)
  local bestAddress, bestFraction
  for _, address in ipairs(nodeAddresses) do
    local fraction = progressFraction(component.proxy(address))
    if fraction and (not bestFraction or fraction < bestFraction) then
      bestAddress, bestFraction = address, fraction
    end
  end
  return bestAddress
end

local function requiredTier(node)
  local ok, required = pcall(node.getRequiredTier)
  if ok and required and required.tier then return required end
end

-- Auto-discovery of IO Nodes per Observation Array (via Tier-1 nanite probe)

local function buildTopologySignature(allNodes)
  local parts = { table.concat(allNodes, ",") }
  for _, arr in ipairs(arrays) do
    table.insert(parts, arr.diode .. "|" .. arr.naniteRedstone .. "|" .. tostring(arr.naniteSide) .. "|" .. tostring(arr.naniteColor))
  end
  return table.concat(parts, ";")
end

local function discoverArrayNodes(allNodes, hasAnyInProgress)
  local sig = buildTopologySignature(allNodes)
  local cached = getCachedSection("arrayNodes")
  local allManual = true
  for _, arr in ipairs(arrays) do
    if not arr.ioNodes or #arr.ioNodes == 0 then allManual = false end
  end
  if allManual then
    log(LEVEL.DEBUG, "Using manual ioNodes from " .. ARRAYS_CONFIG_PATH .. ".")
    return
  end

  if type(cached) == "table" and cached.signature == sig and type(cached.mapping) == "table" then
    local valid = true
    for i, arr in ipairs(arrays) do
      if not arr.ioNodes or #arr.ioNodes == 0 then
        if type(cached.mapping[i]) == "table" and #cached.mapping[i] > 0 then
          arr.ioNodes = cached.mapping[i]
        else
          valid = false
          break
        end
      end
    end
    if valid then
      log(LEVEL.INFO, "Loaded IO Node mapping for " .. #arrays .. " array(s) from cache.")
      return
    end
  end

  if hasAnyInProgress then
    log(LEVEL.WARN, "Probing IO Nodes while mid-craft - safely pausing active nodes with speedDivisor=1000000.")
    for _, addr in ipairs(allNodes) do
      pcall(component.proxy(addr).setSpeedDivisor, 1000000)
    end
  end

  setDispatcherPhase("Probing IO Nodes per Array")
  log(LEVEL.INFO, "Probing " .. #allNodes .. " IO Node(s) across " .. #arrays .. " array(s)...")

  -- Ensure every Observation Array starts empty
  closeAllNaniteBuses()
  for _, arr in ipairs(arrays) do
    local ok, err = extractNanitesForArray(arr, false, true)
    if not ok then fatalError("pre-probe cleanup failed on " .. arr.name .. ": " .. tostring(err)) end
  end
  poll(1.5, 0.1, function()
    for _, addr in ipairs(allNodes) do
      local ok, count = pcall(component.proxy(addr).getAvailableNanites)
      if ok and count and count > 0 then return nil end
    end
    return true
  end)

  local pEditOk, pEditErr = applyPatternInputSizes(1, {})
  if not pEditOk then fatalError("probe could not set Tier 1 size: " .. tostring(pEditErr)) end
  local probePattern, patErr = nanitePattern(1)
  if not probePattern then fatalError("probe requires Tier 1 nanite pattern: " .. tostring(patErr)) end
  local claimed = {}
  local mapping = {}

  for i, arr in ipairs(arrays) do
    if arr.ioNodes and #arr.ioNodes > 0 then
      mapping[i] = arr.ioNodes
      for _, a in ipairs(arr.ioNodes) do claimed[a] = arr.name end
    else
      local openOk, openErr = openNaniteBus(arr, false)
      if not openOk then fatalError("probe failed opening " .. arr.name .. ": " .. tostring(openErr)) end

      local reqOk, reqErr = requestNanitesExact(1, probePattern.outputPerCraft)
      if not reqOk then
        closeNaniteBus(arr)
        fatalError("probe failed pushing T1 nanites to " .. arr.name .. ": " .. tostring(reqErr))
      end

      poll(PROBE_NODE_TIMEOUT, 0.1, function()
        for _, addr in ipairs(allNodes) do
          if not claimed[addr] then
            local ok, count = pcall(component.proxy(addr).getAvailableNanites)
            if ok and count and count > 0 then return true end
          end
        end
      end)
      os.sleep(0.25)

      local found = {}
      for _, addr in ipairs(allNodes) do
        local ok, count = pcall(component.proxy(addr).getAvailableNanites)
        if ok and count and count > 0 then
          if claimed[addr] then
            closeNaniteBus(arr)
            fatalError("IO Node " .. addr .. " responded to both " .. claimed[addr] .. " and " .. arr.name .. " (check Toggle Bus isolation!)")
          end
          claimed[addr] = arr.name
          table.insert(found, addr)
        end
      end

      -- Extract probe nanites while Toggle Bus is still open
      arr.providedTier = 1
      arr.providedNanites = probePattern.outputPerCraft
      local exOk, exErr = extractNanitesForArray(arr, false)
      if not exOk then fatalError("probe cleanup failed on " .. arr.name .. ": " .. tostring(exErr)) end

      if #found == 0 then
        fatalError("probe found 0 IO Nodes for " .. arr.name .. " - check its Toggle Bus, Wireless Connector, and Line-of-Sight hatches.")
      end

      -- Wait for nodes to register 0 nanites before probing the next array
      poll(1.5, 0.1, function()
        for _, addr in ipairs(found) do
          local ok, count = pcall(component.proxy(addr).getAvailableNanites)
          if ok and count and count > 0 then return nil end
        end
        return true
      end)

      arr.ioNodes = found
      mapping[i] = found
      log(LEVEL.INFO, string.format("Discovered %d IO Node(s) on %s.", #found, arr.name))
    end
  end

  local unclaimed = 0
  for _, addr in ipairs(allNodes) do
    if not claimed[addr] then
      unclaimed = unclaimed + 1
      log(LEVEL.WARN, "Unassigned IO Node on network: " .. addr)
    end
  end
  if unclaimed > 0 then
    log(LEVEL.WARN, unclaimed .. " IO Node(s) were not matched to any configured array.")
  end

  if hasAnyInProgress then
    for _, addr in ipairs(allNodes) do
      pcall(component.proxy(addr).setSpeedDivisor, 1)
    end
  end
  saveCachedSection("arrayNodes", { signature = sig, mapping = mapping })
end

-- Per-array error isolation

local function setArrayError(arr, message)
  log(LEVEL.ERROR, "[" .. arr.name .. "] " .. message)
  if arr.assignments then
    for _, a in ipairs(arr.assignments) do
      pcall(component.proxy(a.address).setWorkAllowed, false)
    end
  end
  pcall(setDiodeRecipeFilters, arr, {})
  arr.state = "ERROR"
  arr.errorMessage = message
  renderDirty = true
  sendDiscordMessage("[" .. arr.name .. "] ERROR: " .. message, true)
end

-- Per-array tick (WAITING_CONDENSATE, CRAFTING, FINISHING)

local function tickWaitingCondensateArray(arr, storage)
  if not condensateGateOpenForArray(storage, arr) then return end

  local diodeOk, diodeErr
  if arr.recipe then
    diodeOk, diodeErr = setDiodeFiltersForRecipe(arr, arr.recipe)
  else
    diodeOk, diodeErr = setDiodeFiltersFromNodes(arr, arr.assignments)
  end
  if not diodeOk then
    setArrayError(arr, diodeErr)
    return
  end

  arr.referenceAddress = electReference(activeNodes(arr.assignments))
  arr.state = "CRAFTING"
  arr.swapFailureSeconds = 0
  renderDirty = true
  log(LEVEL.INFO, string.format("[%s] Condensate ready -> starting craft.", arr.name))
end

local function tickCraftingArray(arr)
  local refNode = arr.referenceAddress and component.proxy(arr.referenceAddress) or nil
  local refActive = false
  if refNode then
    local ok, hw = pcall(refNode.hasWork)
    refActive = ok and hw
  end

  local required = refActive and requiredTier(refNode) or nil
  local needReelect = (not refActive) or (required and arr.providedTier and required.tier ~= arr.providedTier)

  if needReelect then
    local active = activeNodes(arr.assignments)
    if #active == 0 then
      arr.state = "FINISHING"
      renderDirty = true
      return
    end
    local newRef = electReference(active)
    if newRef then
      if newRef ~= arr.referenceAddress then
        arr.referenceAddress = newRef
        log(LEVEL.DEBUG, arr.name .. " reference node -> " .. newRef)
      end
      refNode = component.proxy(newRef)
      required = requiredTier(refNode) or required
    end
  end

  if required and required.tier ~= arr.providedTier then
    local ok, err = supplyNanitesForArray(arr, required)
    if not ok then
      log(LEVEL.WARN, arr.name .. " nanite swap FAILED: " .. tostring(err))
      arr.swapFailureSeconds = (arr.swapFailureSeconds or 0) + TICK_INTERVAL
      if arr.swapFailureSeconds >= TIER_SWAP_FAILURE_TIMEOUT then
        setArrayError(arr, "nanite swap failed repeatedly for " .. TIER_SWAP_FAILURE_TIMEOUT .. "s: " .. tostring(err))
        return
      end
    end
  end

  if refNode then
    local frac = progressFraction(refNode)
    if frac then
      local pct = math.floor(frac * 100)
      if pct ~= arr.progressPercent then
        arr.progressPercent = pct
        renderDirty = true
      end
    end
  end
end

local function finishArray(arr)
  local elapsed = math.floor(computer.uptime() - (arr.batchStartUptime or computer.uptime()))
  local timeStr = string.format("%02d:%02d", math.floor(elapsed / 60), elapsed % 60)
  local label = arr.recipe and (arr.recipe.name .. " x" .. arr.recipe.outputCount) or "Resumed batch"
  log(LEVEL.INFO, string.format("[%s] %s finished in %s", arr.name, label, timeStr))
  sendDiscordMessage(string.format("[%s] %s finished processing in %s", arr.name, label, timeStr), false)

  local diodeOk, diodeErr = setDiodeRecipeFilters(arr, {})
  if not diodeOk then
    setArrayError(arr, diodeErr)
    return
  end

  local oldTier = arr.providedTier
  local exOk, exErr = extractNanitesForArray(arr, false)
  if not exOk then
    setArrayError(arr, "extracting nanites on finish: " .. tostring(exErr))
    return
  end

  arr.recipe = nil
  arr.resumed = false
  arr.assignments = nil
  arr.referenceAddress = nil
  arr.desiredTier = nil
  arr.desiredTierName = nil
  arr.progressPercent = nil
  arr.currentTier = nil
  arr.batchStartUptime = nil
  arr.swapFailureSeconds = 0
  arr.state = "IDLE"
  renderDirty = true

  -- Cascade freed pipelined nanites / top up any under-cap non-pipelined peers
  if oldTier then
    if isPipelinedTier(oldTier) then
      clearPipelineDeferrals()
      reconcilePipelinedTiers(nil)
    else
      topUpArraysOnTier(oldTier, arr)
    end
  end
end

-- Dispatcher tick (owns the 1 shared Input Subnet & Pending drive-return Redstone)

local function findIdleArray()
  for _, arr in ipairs(arrays) do
    if arr.state == "IDLE" then return arr end
  end
end

local function tryReturnPendingDrive()
  if not dispatcher.needsDriveReturn then return end
  if dispatcher.state ~= "IDLE" then return end
  if not findIdleArray() then return end

  local rem, err = inputItemCount()
  if not rem then
    log(LEVEL.WARN, tostring(err))
    return
  end
  if rem > 0 then
    -- Input Subnet already has items, no need to pulse
    dispatcher.needsDriveReturn = false
    return
  end

  local ok, pErr = pulseRedstoneReturnDrives()
  if not ok then
    dispatcher.state = "HALTED"
    dispatcher.haltReason = pErr
    setDispatcherPhase("HALTED: " .. pErr)
    sendDiscordMessage("Dispatcher HALTED: " .. pErr, true)
    return
  end
  dispatcher.needsDriveReturn = false
  renderDirty = true
end

local function tickDispatcher(storage)
  if dispatcher.state == "HALTED" then return end

  tryReturnPendingDrive()

  if dispatcher.state == "IDLE" then
    local idleArr = findIdleArray()
    if not idleArr then
      if dispatcher.phase ~= "All arrays busy" then
        dispatcher.phase = "All arrays busy"
        renderDirty = true
      end
      return
    end
    if dispatcher.phase ~= "Waiting for recipe" then
      dispatcher.phase = "Waiting for recipe"
      renderDirty = true
    end

    local now = computer.uptime()
    if (now - dispatcher.lastInputPoll) < 0.5 then return end
    dispatcher.lastInputPoll = now

    local count = inputItemCount()
    if count and count > 0 then
      dispatcher.state = "SETTLING"
      dispatcher.settleUntil = now + INPUT_SETTLE_TIME
      dispatcher.lastSettledCount = count
      dispatcher.phase = "Settling input items"
      renderDirty = true
    end

  elseif dispatcher.state == "SETTLING" then
    if computer.uptime() < (dispatcher.settleUntil or 0) then return end
    local idleArr = findIdleArray()
    if not idleArr then
      dispatcher.state = "IDLE"
      return
    end

    -- If items are still arriving from the Pending IO Port, keep settling until the count stabilizes
    if not dispatcher.lastMatchError then
      local curCount = inputItemCount()
      if curCount and curCount > (dispatcher.lastSettledCount or 0) then
        dispatcher.lastSettledCount = curCount
        dispatcher.settleUntil = computer.uptime() + INPUT_SETTLE_TIME
        return
      end
    end

    local recipe, err, errKind = tryIdentifyRecipe()
    if not recipe then
      if errKind == "retry" then
        if dispatcher.lastMatchError ~= err then
          log(LEVEL.WARN, err .. " (retrying every " .. NO_MATCH_RETRY_INTERVAL .. "s)")
          sendDiscordMessage("Dispatcher waiting: " .. err .. " (retrying every " .. NO_MATCH_RETRY_INTERVAL .. "s)", true)
          dispatcher.lastMatchError = err
        end
        dispatcher.settleUntil = computer.uptime() + NO_MATCH_RETRY_INTERVAL
        dispatcher.phase = "No pattern match (retrying every " .. NO_MATCH_RETRY_INTERVAL .. "s)"
        renderDirty = true
      elseif err then
        if errKind == true then
          dispatcher.state = "HALTED"
          dispatcher.haltReason = err
          setDispatcherPhase("HALTED: " .. err)
          log(LEVEL.ERROR, err)
          sendDiscordMessage("Dispatcher HALTED: " .. err, true)
        else
          log(LEVEL.WARN, err)
          dispatcher.state = "IDLE"
        end
      else
        if dispatcher.lastMatchError then
          log(LEVEL.INFO, "Input Subnet cleared -> resuming dispatcher.")
          dispatcher.lastMatchError = nil
        end
        dispatcher.state = "IDLE"
      end
      return
    end

    if dispatcher.lastMatchError then
      log(LEVEL.INFO, "Input Subnet recipe matched on retry (" .. recipe.name .. ") -> resuming dispatcher.")
      dispatcher.lastMatchError = nil
    end

    -- Immediately start IO Nodes on idleArr (with Diode closed & 0 nanites) so items drain out
    -- of the shared Input Subnet right away, avoiding head-of-line blocking if condensate isn't ready yet!
    local closeOk, closeErr = setDiodeRecipeFilters(idleArr, {})
    if not closeOk then
      setArrayError(idleArr, closeErr)
      dispatcher.state = "IDLE"
      return
    end

    idleArr.recipe = recipe
    idleArr.batchStartUptime = computer.uptime()
    idleArr.assignments = splitParallels(recipe.copies, idleArr.ioNodes)
    for _, a in ipairs(idleArr.assignments) do
      local node = component.proxy(a.address)
      local minOk = pcall(node.setMinParallel, a.count)
      local maxOk = pcall(node.setMaxParallel, a.count)
      if not minOk or not maxOk then
        log(LEVEL.WARN, idleArr.name .. " " .. a.address .. " failed to set parallels to " .. a.count)
      end
    end

    idleArr.pendingNodes = {}
    for _, a in ipairs(idleArr.assignments) do
      idleArr.pendingNodes[a.address] = true
      if not pcall(component.proxy(a.address).setWorkAllowed, true) then
        log(LEVEL.WARN, idleArr.name .. " " .. a.address .. " failed to enable work.")
      end
    end

    idleArr.startDeadline = computer.uptime() + NODE_STARTUP_TIMEOUT
    idleArr.state = "STARTING"
    dispatcher.activeArray = idleArr
    dispatcher.state = "STARTING"
    dispatcher.phase = idleArr.name .. ": starting " .. #idleArr.assignments .. " nodes"
    log(LEVEL.INFO, string.format("[%s] %s x%d (%d copies) -> loading %d node(s)",
      idleArr.name, recipe.name, recipe.outputCount, recipe.copies, #idleArr.assignments))
    renderDirty = true

  elseif dispatcher.state == "STARTING" then
    local arr = dispatcher.activeArray
    for addr in pairs(arr.pendingNodes) do
      local node = component.proxy(addr)
      local ok, hasWork = pcall(node.hasWork)
      if ok and hasWork then
        pcall(node.setWorkAllowed, false)
        arr.pendingNodes[addr] = nil
      end
    end

    if next(arr.pendingNodes) == nil then
      -- All assigned IO Nodes picked up work; verify Input Subnet is now empty
      local remaining, err = inputItemCount()
      if not remaining then
        dispatcher.state = "HALTED"
        setDispatcherPhase("HALTED: " .. tostring(err))
        sendDiscordMessage("Dispatcher HALTED: " .. tostring(err), true)
      elseif remaining > 0 then
        local msg = "Input Subnet still has " .. remaining .. " item(s) after " .. arr.name .. " started - refusing to return drive."
        dispatcher.state = "HALTED"
        dispatcher.haltReason = msg
        setDispatcherPhase("HALTED: " .. msg)
        log(LEVEL.ERROR, msg)
        sendDiscordMessage("Dispatcher HALTED: " .. msg, true)
      end

      -- Park arr in per-array WAITING_CONDENSATE (0 nanites = safely frozen at 0% until condensate is ready).
      -- If condensate is already ready, tickWaitingCondensateArray promotes it to CRAFTING immediately!
      arr.referenceAddress = electReference(activeNodes(arr.assignments))
      arr.state = "WAITING_CONDENSATE"
      arr.swapFailureSeconds = 0
      dispatcher.activeArray = nil
      renderDirty = true

      if dispatcher.state ~= "HALTED" then
        dispatcher.state = "IDLE"
        dispatcher.needsDriveReturn = true
        tryReturnPendingDrive()
      end
      return
    end

    if computer.uptime() >= (arr.startDeadline or 0) then
      local stuck = {}
      for addr in pairs(arr.pendingNodes) do table.insert(stuck, addr) end
      setArrayError(arr, #stuck .. " IO Node(s) never picked up work within " .. NODE_STARTUP_TIMEOUT .. "s: " .. table.concat(stuck, ", "))
      dispatcher.activeArray = nil
      dispatcher.state = "HALTED"
      setDispatcherPhase("HALTED: " .. arr.name .. " startup timeout (check Input Subnet)")
    end
  end
end

-- Startup & Config Generation

local function loadConfig()
  local file = io.open(CONFIG_PATH, "r")
  if not file then
    file = io.open(CONFIG_PATH, "w")
    if file then
      for _, entry in ipairs(CONFIG_DEFAULTS) do file:write(entry[1] .. "=" .. tostring(entry[2]) .. "\n") end
      file:close()
    end
    return
  end
  for line in file:lines() do
    local key, raw = line:match("^%s*(%a+)%s*=%s*(.-)%s*$")
    if key and config[key] ~= nil then
      local value = raw:match('^"(.*)"$') or raw:match("^'(.*)'$") or raw
      if type(config[key]) == "boolean" then value = value:lower() == "true"
      elseif type(config[key]) == "number" then value = tonumber(value) or config[key] end
      config[key] = value
    end
  end
  file:close()
end

local function writeArraysConfigTemplate()
  local diodes = addresses("bec_diode")
  local ifaces = addresses("me_interface")
  local redstones = addresses("redstone")

  local lines = {
    "-- Multi-Array BEC Controller Configuration",
    "-- You may use unambiguous UUID prefixes (e.g. first 6-8 chars) instead of full UUIDs.",
    "-- Side numbers: 0=bottom, 1=top, 2=north, 3=south, 4=west, 5=east (nil = all sides)",
    "--",
    "-- Detected components on this network:",
    "--   bec_diode (" .. #diodes .. "): " .. table.concat(diodes, ", "),
    "--   me_interface (" .. #ifaces .. "): " .. table.concat(ifaces, ", "),
    "--   redstone (" .. #redstones .. "): " .. table.concat(redstones, ", "),
    "",
    "return {",
    '  inputRedstone = "' .. (redstones[1] or "PUT-INPUT-REDSTONE-UUID") .. '",',
    "  inputReturnSide = nil, -- nil = pulse all 6 sides like original",
    '  inputInterface = "' .. (ifaces[1] or "PUT-MAGENTA-INPUT-INTERFACE-UUID") .. '",',
    '  naniteRoutingInterface = "' .. (ifaces[2] or "PUT-NANITE-ROUTING-INTERFACE-UUID") .. '",',
    "  maxNanitesPerArray = 30720,",
    "",
    "  -- Add 1 entry per Observation Array (up to 16+). IO Nodes are auto-discovered at startup!",
    "  arrays = {",
  }
  for i = 1, math.max(2, #diodes) do
    table.insert(lines, "    {")
    table.insert(lines, '      name = "Array ' .. i .. '",')
    table.insert(lines, '      diode = "' .. (diodes[i] or ("PUT-DIODE-" .. i .. "-UUID")) .. '",')
    table.insert(lines, '      naniteRedstone = "' .. (redstones[i + 1] or ("PUT-TOGGLE-RS-" .. i .. "-UUID")) .. '",')
    table.insert(lines, "      naniteSide = nil, -- set 0..5 if Toggle Buses are directly adjacent")
    table.insert(lines, "    },")
  end
  table.insert(lines, "  },")
  table.insert(lines, "}")

  local file = assert(io.open(ARRAYS_CONFIG_PATH, "w"))
  file:write(table.concat(lines, "\n") .. "\n")
  file:close()
end

local function loadArraysConfig()
  local loader, loadErr = loadfile(ARRAYS_CONFIG_PATH)
  if not loader then fatalError("syntax error in " .. ARRAYS_CONFIG_PATH .. ": " .. tostring(loadErr)) end
  local ok, raw = pcall(loader)
  if not ok or type(raw) ~= "table" then fatalError(ARRAYS_CONFIG_PATH .. " must return a table") end

  local inputRs, err = resolveAddress(raw.inputRedstone, "redstone", "inputRedstone")
  if not inputRs then fatalError(err) end
  local inputIf, err2 = resolveAddress(raw.inputInterface, "me_interface", "inputInterface")
  if not inputIf then fatalError(err2) end
  local routingIf, err3 = resolveAddress(raw.naniteRoutingInterface, "me_interface", "naniteRoutingInterface")
  if not routingIf then fatalError(err3) end
  if inputIf == routingIf then
    fatalError("inputInterface and naniteRoutingInterface cannot be the same me_interface")
  end

  arraysConfig = {
    inputRedstone = inputRs,
    inputReturnSide = raw.inputReturnSide,
    inputInterface = inputIf,
    naniteRoutingInterface = routingIf,
  }
  maxNanitesPerArray = tonumber(raw.maxNanitesPerArray) or DEFAULT_MAX_NANITES_PER_ARRAY

  if type(raw.arrays) ~= "table" or #raw.arrays == 0 then
    fatalError(ARRAYS_CONFIG_PATH .. " must define at least one entry in arrays")
  end

  arrays = {}
  local usedDiodes = {}
  for i, entry in ipairs(raw.arrays) do
    local name = entry.name or ("Array " .. i)
    local diodeAddr, dErr = resolveAddress(entry.diode, "bec_diode", name .. ".diode")
    if not diodeAddr then fatalError(dErr) end
    if usedDiodes[diodeAddr] then fatalError("duplicate bec_diode " .. diodeAddr .. " in " .. ARRAYS_CONFIG_PATH) end
    usedDiodes[diodeAddr] = true

    local rsAddr, rErr = resolveAddress(entry.naniteRedstone, "redstone", name .. ".naniteRedstone")
    if not rsAddr then fatalError(rErr) end
    if rsAddr == inputRs and entry.naniteSide == nil then
      fatalError(name .. ".naniteRedstone cannot share inputRedstone without a distinct naniteSide")
    end

    local resolvedNodes
    if type(entry.ioNodes) == "table" and #entry.ioNodes > 0 then
      resolvedNodes = {}
      for _, prefix in ipairs(entry.ioNodes) do
        local nodeAddr, nErr = resolveAddress(prefix, "bec_io_node", name .. ".ioNodes")
        if not nodeAddr then fatalError(nErr) end
        table.insert(resolvedNodes, nodeAddr)
      end
    end

    table.insert(arrays, {
      index = i,
      name = name,
      diode = diodeAddr,
      naniteRedstone = rsAddr,
      naniteSide = entry.naniteSide,
      naniteColor = entry.naniteColor,
      ioNodes = resolvedNodes,
      state = "IDLE",
      providedTier = nil,
      providedNanites = 0,
      desiredTier = nil,
      swapFailureSeconds = 0,
    })
  end
end

-- 100% Zero-Config Auto-Discovery (used when /home/arrays.cfg is not present):
-- Automatically discovers every Observation Array's Toggle Bus Redstone I/O, its 16 IO Nodes,
-- its nearest Maxwell Gate (bec_diode via getCoordinates), the Nanite Routing ME Interface,
-- the Magenta Input ME Interface, and the Pending/Input drive-return Redstone I/O.
local function autoDiscoverTopology(allNodes, hasAnyInProgress)
  local allDiodes = addresses("bec_diode")
  local allIfaces = addresses("me_interface")
  local allRedstones = addresses("redstone")

  if #allDiodes == 0 then fatalError("no bec_diode (Maxwell Gate) components found") end
  if #allIfaces ~= 2 then
    fatalError(string.format("Zero-config expects exactly 2 me_interface blocks (Magenta Input + Nanite Routing), found %d. Add adapters or create %s.", #allIfaces, ARRAYS_CONFIG_PATH))
  end
  if #allRedstones ~= (#allDiodes + 1) then
    fatalError(string.format("Zero-config expects %d redstone I/Os (1 Input + %d Toggle Buses), found %d. Check wiring or create %s.", #allDiodes + 1, #allDiodes, #allRedstones, ARRAYS_CONFIG_PATH))
  end

  local sig = table.concat({
    table.concat(allNodes, ","),
    table.concat(allDiodes, ","),
    table.concat(allIfaces, ","),
    table.concat(allRedstones, ","),
  }, "|")

  local cached = getCachedSection("autoTopology")
  if type(cached) == "table" and cached.signature == sig and type(cached.arrays) == "table" and #cached.arrays == #allDiodes then
    arraysConfig = {
      inputRedstone = cached.inputRedstone,
      inputReturnSide = nil,
      inputInterface = cached.inputInterface,
      naniteRoutingInterface = cached.naniteRoutingInterface,
    }
    arrays = {}
    for i, entry in ipairs(cached.arrays) do
      table.insert(arrays, {
        index = i,
        name = entry.name or ("Array " .. i),
        diode = entry.diode,
        naniteRedstone = entry.naniteRedstone,
        naniteSide = nil,
        naniteColor = nil,
        ioNodes = entry.ioNodes,
        state = "IDLE",
        providedTier = nil,
        providedNanites = 0,
        desiredTier = nil,
        swapFailureSeconds = 0,
      })
    end
    log(LEVEL.INFO, "Loaded full topology (" .. #arrays .. " array(s)) from cache.")
    return
  end

  if hasAnyInProgress then
    log(LEVEL.WARN, "Topology changed (or cache missing) while IO Nodes are mid-craft - safely pausing active nodes during probe.")
    for _, addr in ipairs(allNodes) do
      pcall(component.proxy(addr).setSpeedDivisor, 1000000)
    end
  end

  setDispatcherPhase("Auto-discovering " .. #allDiodes .. " array(s)")
  log(LEVEL.INFO, string.format("Auto-discovering topology: %d diodes, %d IO nodes, %d redstones...", #allDiodes, #allNodes, #allRedstones))
  closeAllRedstonesRaw()

  -- If any IO Node has leftover nanites from a prior run, clear them first
  local function anyNodeHasNanites()
    for _, addr in ipairs(allNodes) do
      local ok, cnt = pcall(component.proxy(addr).getAvailableNanites)
      if ok and cnt and cnt > 0 then return true end
    end
    return false
  end

  if anyNodeHasNanites() then
    log(LEVEL.INFO, "Clearing leftover nanites from arrays before probing...")
    for pass = 1, 2 do
      if not anyNodeHasNanites() then break end
      for rsIdx, rs in ipairs(allRedstones) do
        if not anyNodeHasNanites() then break end
        setDispatcherPhase(string.format("Auto-discovery: clearing nanites (pass %d/2, RS %d/%d)", pass, rsIdx, #allRedstones))
        setRedstoneOutput(rs, nil, nil, true)
        os.sleep(0.45)
        pcall(extractNanitesRaw)
        setRedstoneOutput(rs, nil, nil, false)
        os.sleep(0.15)
      end
      poll(1.5, 0.1, function() return not anyNodeHasNanites() end)
    end
    if anyNodeHasNanites() then
      log(LEVEL.WARN, "Some IO Nodes still report nanites after 2 cleanup passes - proceeding with probe.")
    end
  end

  setDispatcherPhase("Auto-discovery: preparing Tier-1 probe...")
  -- Set Tier 1 probe pattern inputs to 1 so auto-discovery only moves 1 nanite per input
  local pEditOk, pEditErr = applyPatternInputSizes(1, {})
  if not pEditOk then fatalError("auto-discovery could not set Tier 1 probe size: " .. tostring(pEditErr)) end

  local probePattern, patErr = nanitePattern(1)
  if not probePattern then fatalError("auto-discovery requires Tier 1 nanite pattern: " .. tostring(patErr)) end

  -- Start 1 waiting Tier-1 craft job; it completes the moment a real Toggle Bus Redstone I/O opens!
  local job, jobErr = startNaniteCraftJob(1, probePattern.outputPerCraft)
  if not job then fatalError("auto-discovery probe craft failed: " .. tostring(jobErr)) end
  os.sleep(0.15)
  local earlyOk, earlyDone = pcall(job.isDone)
  if earlyOk and earlyDone then
    fatalError("Tier-1 probe completed while all Redstone I/Os were OFF - use normal ME Toggle Buses (not Inverted) and check for external redstone.")
  end

  local foundGroups = {}
  local usedRedstones = {}
  local claimedNodes = {}
  local routingIf, inputIf

  -- Snapshot probe-item counts on both me_interface blocks before probing so routingIf
  -- detection stays 100% accurate even if the Input Subnet currently holds Carbon Nanites.
  local function countProbeItemInIface(ifAddr)
    local ok, items = pcall(component.proxy(ifAddr).getItemsInNetwork)
    if not ok or type(items) ~= "table" then return 0 end
    local sum = 0
    for _, item in ipairs(items) do
      if item.name == probePattern.itemName and item.damage == probePattern.itemDamage then
        sum = sum + (item.size or 0)
      end
    end
    return sum
  end
  local ifaceBefore = {}
  for _, ifAddr in ipairs(allIfaces) do ifaceBefore[ifAddr] = countProbeItemInIface(ifAddr) end

  for rsIdx, rs in ipairs(allRedstones) do
    if #foundGroups >= #allDiodes then break end

    setDispatcherPhase(string.format("Auto-discovery: testing RS %d/%d (found %d/%d arrays)", rsIdx, #allRedstones, #foundGroups, #allDiodes))
    setRedstoneOutput(rs, nil, nil, true)
    local completed = poll(PROBE_RS_WAIT, TOGGLE_BUS_POLL_INTERVAL, function()
      local ok, done = pcall(job.isDone)
      return ok and done
    end)

    if completed then
      setDispatcherPhase(string.format("Auto-discovery: scanning IO Nodes for Toggle Bus #%d/%d...", #foundGroups + 1, #allDiodes))
      -- Identify which me_interface is the Nanite Routing Subnet (count increased by probe nanites!)
      if not routingIf then
        for _, ifAddr in ipairs(allIfaces) do
          if countProbeItemInIface(ifAddr) > (ifaceBefore[ifAddr] or 0) then
            routingIf = ifAddr
            break
          end
        end
        if not routingIf then
          for _, ifAddr in ipairs(allIfaces) do
            if countProbeItemInIface(ifAddr) > 0 then routingIf = ifAddr; break end
          end
        end
        if routingIf then
          for _, ifAddr in ipairs(allIfaces) do
            if ifAddr ~= routingIf then inputIf = ifAddr end
          end
        end
      end

      -- Discover all bec_io_node linked to this Observation Array
      poll(PROBE_NODE_TIMEOUT, 0.1, function()
        for _, addr in ipairs(allNodes) do
          if not claimedNodes[addr] then
            local ok, cnt = pcall(component.proxy(addr).getAvailableNanites)
            if ok and cnt and cnt > 0 then return true end
          end
        end
      end)
      os.sleep(0.25)

      local groupNodes = {}
      for _, addr in ipairs(allNodes) do
        local ok, cnt = pcall(component.proxy(addr).getAvailableNanites)
        if ok and cnt and cnt > 0 then
          if claimedNodes[addr] then
            setRedstoneOutput(rs, nil, nil, false)
            fatalError("IO Node " .. addr .. " responded to multiple Toggle Buses (check Toggle Bus isolation!)")
          end
          claimedNodes[addr] = true
          table.insert(groupNodes, addr)
        end
      end

      -- Extract probe nanites back into Main Nanite Subnet before closing Toggle Bus
      setDispatcherPhase(string.format("Auto-discovery: extracting probe nanites (#%d/%d)...", #foundGroups + 1, #allDiodes))
      local exOk, exErr = extractNanitesRaw()
      setRedstoneOutput(rs, nil, nil, false)
      if not exOk then fatalError("auto-discovery extraction failed: " .. tostring(exErr)) end

      if #groupNodes == 0 then
        fatalError("Toggle Bus " .. rs .. " accepted nanites but 0 IO Nodes reported them - check Line-of-Sight hatches.")
      end

      log(LEVEL.INFO, string.format("Found Toggle Bus #%d/%d (%s): %d IO Node(s).", #foundGroups + 1, #allDiodes, rs:sub(1, 6), #groupNodes))

      poll(1.5, 0.1, function()
        for _, addr in ipairs(groupNodes) do
          local ok, cnt = pcall(component.proxy(addr).getAvailableNanites)
          if ok and cnt and cnt > 0 then return nil end
        end
        return true
      end)

      usedRedstones[rs] = true
      table.insert(foundGroups, { naniteRedstone = rs, ioNodes = groupNodes })

      -- Queue next waiting probe job if more arrays remain
      if #foundGroups < #allDiodes then
        job, jobErr = startNaniteCraftJob(1, probePattern.outputPerCraft)
        if not job then fatalError("auto-discovery probe craft failed: " .. tostring(jobErr)) end
      end
    else
      -- Not a Toggle Bus (most likely inputRedstone); leave waiting `job` alive for the next rs!
      setRedstoneOutput(rs, nil, nil, false)
      log(LEVEL.INFO, string.format("RS %d/%d (%s): not a Toggle Bus (skipped).", rsIdx, #allRedstones, rs:sub(1, 6)))
    end
  end

  if #foundGroups < #allDiodes then
    pcall(function() if job and job.cancel then job.cancel() end end)
    fatalError(string.format("Auto-discovery found only %d Toggle Bus(es) for %d bec_diode(s) - check Toggle Bus wiring & OC cables.", #foundGroups, #allDiodes))
  end
  if not routingIf or not inputIf then
    fatalError("Auto-discovery could not distinguish naniteRoutingInterface from inputInterface - check OC Adapters.")
  end

  local inputRs
  for _, rs in ipairs(allRedstones) do
    if not usedRedstones[rs] then inputRs = rs end
  end
  if not inputRs then fatalError("Auto-discovery could not identify inputRedstone.") end

  setDispatcherPhase(string.format("Auto-discovery: pairing %d Maxwell Gate(s)...", #allDiodes))
  -- Compute 3D centroid of each group's IO Nodes and pair each group with its closest bec_diode
  for _, grp in ipairs(foundGroups) do
    local sx, sy, sz, n = 0, 0, 0, 0
    for _, addr in ipairs(grp.ioNodes) do
      local x, y, z = getMachineCoords(addr)
      if x then
        sx, sy, sz, n = sx + x, sy + y, sz + z, n + 1
      end
    end
    if n == 0 then
      fatalError("bec_io_node does not expose getCoordinates() in this build - please create " .. ARRAYS_CONFIG_PATH .. " to pair bec_diode manually.")
    end
    grp.cx, grp.cy, grp.cz = sx / n, sy / n, sz / n
  end

  local diodeCoords = {}
  for _, dAddr in ipairs(allDiodes) do
    local x, y, z = getMachineCoords(dAddr)
    if not x then
      fatalError("bec_diode does not expose getCoordinates() in this build - please create " .. ARRAYS_CONFIG_PATH .. " to pair bec_diode manually.")
    end
    diodeCoords[dAddr] = { x = x, y = y, z = z }
  end

  local pairsList = {}
  for gi, grp in ipairs(foundGroups) do
    for _, dAddr in ipairs(allDiodes) do
      local dc = diodeCoords[dAddr]
      local dx, dy, dz = grp.cx - dc.x, grp.cy - dc.y, grp.cz - dc.z
      table.insert(pairsList, { gi = gi, diode = dAddr, distSq = dx * dx + dy * dy + dz * dz })
    end
  end
  table.sort(pairsList, function(a, b) return a.distSq < b.distSq end)

  local pairedGroup, pairedDiode = {}, {}
  for _, p in ipairs(pairsList) do
    if not pairedGroup[p.gi] and not pairedDiode[p.diode] then
      pairedGroup[p.gi] = true
      pairedDiode[p.diode] = true
      foundGroups[p.gi].diode = p.diode
      foundGroups[p.gi].diodeDist = math.floor(math.sqrt(p.distSq) + 0.5)
    end
  end

  -- Sort arrays spatially (X, then Z, then Y) for consistent Array 1..N numbering
  table.sort(foundGroups, function(a, b)
    if math.abs(a.cx - b.cx) > 2 then return a.cx < b.cx end
    if math.abs(a.cz - b.cz) > 2 then return a.cz < b.cz end
    return a.cy < b.cy
  end)

  arraysConfig = {
    inputRedstone = inputRs,
    inputReturnSide = nil,
    inputInterface = inputIf,
    naniteRoutingInterface = routingIf,
  }
  arrays = {}
  local cachedArrays = {}
  for i, grp in ipairs(foundGroups) do
    local name = "Array " .. i
    table.insert(arrays, {
      index = i,
      name = name,
      diode = grp.diode,
      naniteRedstone = grp.naniteRedstone,
      naniteSide = nil,
      naniteColor = nil,
      ioNodes = grp.ioNodes,
      state = "IDLE",
      providedTier = nil,
      providedNanites = 0,
      desiredTier = nil,
      swapFailureSeconds = 0,
    })
    table.insert(cachedArrays, {
      name = name,
      diode = grp.diode,
      naniteRedstone = grp.naniteRedstone,
      ioNodes = grp.ioNodes,
    })
    log(LEVEL.INFO, string.format("%s: %d IO Nodes, Diode %s (~%dm away), ToggleRS %s",
      name, #grp.ioNodes, grp.diode:sub(1, 6), grp.diodeDist or 0, grp.naniteRedstone:sub(1, 6)))
    if #grp.ioNodes ~= 16 then
      log(LEVEL.WARN, string.format("%s discovered %d IO Node(s) (expected 16) - check Line-of-Sight hatches & OC cables.", name, #grp.ioNodes))
    end
    if (grp.diodeDist or 0) > 80 then
      log(LEVEL.WARN, string.format("%s paired with Diode %s (%dm away) - make sure each Maxwell Gate is built closest to its own Observation Array.", name, grp.diode:sub(1, 6), grp.diodeDist))
    end
  end

  local unclaimedNodes = 0
  for _, addr in ipairs(allNodes) do
    if not claimedNodes[addr] then
      unclaimedNodes = unclaimedNodes + 1
      log(LEVEL.WARN, "Unclaimed IO Node (did not respond to any Toggle Bus): " .. addr)
    end
  end
  if unclaimedNodes > 0 then
    log(LEVEL.WARN, unclaimedNodes .. " IO Node(s) were not matched to any Observation Array.")
  end

  if hasAnyInProgress then
    for _, addr in ipairs(allNodes) do
      pcall(component.proxy(addr).setSpeedDivisor, 1)
    end
    log(LEVEL.INFO, "Restored speedDivisor=1 on all IO Nodes after mid-craft probe.")
  end

  saveCachedSection("autoTopology", {
    signature = sig,
    inputRedstone = inputRs,
    inputInterface = inputIf,
    naniteRoutingInterface = routingIf,
    arrays = cachedArrays,
  })
  log(LEVEL.INFO, "Auto-discovery complete and cached.")
end

local function readShrc()
  local file = io.open(SHRC_PATH, "r")
  if not file then return "" end
  local content = file:read("*a") or ""
  file:close()
  return content
end

local function ensureAutorun()
  if readShrc():find(SCRIPT_PATH, 1, true) then return end
  local file = io.open(SHRC_PATH, "a")
  if not file then return end
  file:write(SCRIPT_PATH .. "\n")
  file:close()
end

local function removeAutorun()
  local content = readShrc()
  if not content:find(SCRIPT_PATH, 1, true) then return end
  local kept = {}
  for line in (content .. "\n"):gmatch("(.-)\n") do
    if not line:find(SCRIPT_PATH, 1, true) then table.insert(kept, line) end
  end
  local file = io.open(SHRC_PATH, "w")
  if not file then return end
  file:write(table.concat(kept, "\n") .. (#kept > 0 and "\n" or ""))
  file:close()
end

local function startup()
  setDispatcherPhase("Starting Up (Loading Config)")
  loadConfig()
  if config.enableAutoStart then ensureAutorun() else removeAutorun() end

  syncRealTime()
  log(LEVEL.INFO, "BEC Controller (Multi-Array v" .. VERSION .. ") starting.")

  setDispatcherPhase("Starting Up (Checking IO Nodes)")
  local allNodes = addresses("bec_io_node")
  if #allNodes == 0 then fatalError("no bec_io_node components found") end

  local anyInProgress = false
  for _, addr in ipairs(allNodes) do
    local node = component.proxy(addr)
    pcall(node.setWorkAllowed, false)
    pcall(node.setSpeedDivisor, 1)
    local ok, hw = pcall(node.hasWork)
    if ok and hw then anyInProgress = true end
  end
  log(LEVEL.DEBUG, "Disabled " .. #allNodes .. " IO Node(s) at startup.")

  setDispatcherPhase("Starting Up (Verifying Extraction Cell)")
  verifyExtractionCell()

  setDispatcherPhase("Starting Up (Scanning Nanite Dual Interface)")
  scanNaniteDualInterface()

  setDispatcherPhase("Starting Up (Verifying Nanite Patterns)")
  for tier = 1, NANITE_TIER_COUNT do
    local _, patErr = nanitePattern(tier)
    if patErr then
      if tier == 1 then fatalError(patErr .. " at startup") end
      log(LEVEL.WARN, "Startup check: " .. patErr)
    end
  end

  if filesystem.exists(ARRAYS_CONFIG_PATH) then
    setDispatcherPhase("Starting Up (Loading arrays.cfg)")
    loadArraysConfig()
    closeAllNaniteBuses()
    discoverArrayNodes(allNodes, anyInProgress)
  else
    autoDiscoverTopology(allNodes, anyInProgress)
    closeAllNaniteBuses()
  end

  setDispatcherPhase("Starting Up (Initializing Diodes)")
  for _, arr in ipairs(arrays) do
    initializeDiodeWaterFilter(arr)
  end

  setDispatcherPhase("Starting Up (Loading Recipe Patterns)")
  getRecipePatterns(false)

  -- Resume any arrays with in-progress IO Nodes from before restart
  local resumedAny = false
  for _, arr in ipairs(arrays) do
    local resumed = {}
    for _, addr in ipairs(arr.ioNodes) do
      local node = component.proxy(addr)
      local ok, hw = pcall(node.hasWork)
      if ok and hw then
        local cOk, cnt = pcall(node.getMaxParallel)
        table.insert(resumed, { address = addr, count = cOk and cnt or 0 })
      end
    end
    if #resumed > 0 then
      resumedAny = true
      log(LEVEL.WARN, string.format("[%s] Resuming %d in-progress IO Node(s).", arr.name, #resumed))
      arr.assignments = resumed
      arr.resumed = true
      arr.batchStartUptime = computer.uptime()
      arr.referenceAddress = electReference(activeNodes(resumed))

      local isParkedAtZero = false
      if arr.referenceAddress then
        local ref = component.proxy(arr.referenceAddress)
        local tOk, pTier = pcall(ref.getProvidedTier)
        local nOk, pAmt = pcall(ref.getAvailableNanites)
        local pOk, prog = pcall(ref.getWorkProgress)
        if tOk and pTier and pTier.tier and nOk and pAmt and pAmt > 0 then
          arr.providedTier = pTier.tier
          arr.desiredTier = pTier.tier
          arr.providedNanites = pAmt
          arr.currentTier = pTier.name and (TIER_DISPLAY_NAMES[pTier.name] or pTier.name) or ("T" .. pTier.tier)
          arr.desiredTierName = arr.currentTier
          local sInfo = naniteSlots[pTier.tier]
          if sInfo then
            local lent = {}
            local rem = pAmt
            local bulks = {}
            for _, inp in ipairs(sInfo.inputs) do
              if inp.isMarker then
                lent[inp.key] = (lent[inp.key] or 0) + 1
                rem = math.max(0, rem - 1)
              else
                table.insert(bulks, inp)
              end
            end
            if #bulks > 0 and rem > 0 then
              local perB = math.floor(rem / #bulks)
              for idxB, inp in ipairs(bulks) do
                local amt = (idxB == #bulks) and (rem - perB * (#bulks - 1)) or perB
                lent[inp.key] = (lent[inp.key] or 0) + amt
              end
            end
            arr.lentItems = lent
            arr.lentEstimated = true
          end
        elseif pOk and (prog or 0) == 0 and (not nOk or (pAmt or 0) == 0) then
          isParkedAtZero = true
        end
      end

      if isParkedAtZero then
        setDiodeRecipeFilters(arr, {})
        arr.state = "WAITING_CONDENSATE"
        log(LEVEL.INFO, string.format("[%s] Resumed parked at 0%% -> WAITING_CONDENSATE.", arr.name))
      else
        local dOk, dErr = setDiodeFiltersFromNodes(arr, resumed)
        if not dOk then
          setArrayError(arr, dErr)
        else
          arr.state = "CRAFTING"
        end
      end
    end
  end
  if resumedAny and (inputItemCount() or 1) == 0 then
    dispatcher.needsDriveReturn = true
  end

  local storageAddr, storage = firstComponent("bec_storage")
  if not storageAddr then fatalError("could not find bec_storage (Containment Field)") end
  liveRenderOnLog = false
  setDispatcherPhase("Ready")
  return storage
end

local function handleError(err, context)
  if isInterrupted(err) then performShutdown() end
  pcall(closeAllNaniteBuses)
  fatalError("unexpected error" .. context .. ": " .. tostring(err))
end

local startupOk, storageOrErr = pcall(startup)
if not startupOk then
  handleError(storageOrErr, " during startup")
end
local storage = storageOrErr

while true do
  local ok, err = pcall(function()
    local ev, rsAddr, _, _, newVal = event.pull(TICK_INTERVAL, "redstone_changed")
    if ev == "redstone_changed" and rsAddr == arraysConfig.inputRedstone and newVal and newVal > 0 then
      if dispatcher.state == "IDLE" and findIdleArray() then
        dispatcher.state = "SETTLING"
        dispatcher.settleUntil = computer.uptime() + INPUT_SETTLE_TIME
        dispatcher.phase = "Settling input items"
        renderDirty = true
      end
    end

    -- 1. Advance all active arrays (WAITING_CONDENSATE -> CRAFTING -> FINISHING)
    for _, arr in ipairs(arrays) do
      if arr.state == "WAITING_CONDENSATE" then
        tickWaitingCondensateArray(arr, storage)
      end
      if arr.state == "CRAFTING" then
        tickCraftingArray(arr)
      end
      if arr.state == "FINISHING" then
        finishArray(arr)
      end
    end

    -- 2. Advance the shared Input Subnet dispatcher
    tickDispatcher(storage)

    render(false)
  end)
  if not ok then handleError(err, "") end
end
