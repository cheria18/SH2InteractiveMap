-- ============================================================================
-- Silent Hill 2 Remake - In-Game Interactive Map Mod (SH2InteractiveMap v1.0.7)
-- Target: Unreal Engine 5.1 (Win64 Shipping) / UE4SS v4.0.0
--
-- Architecture:
--   * ZERO startup NotifyOnNewObject and ZERO load-time Blueprint hooks.
--   * 5.0 s boot grace window + lightweight 200 ms LoopAsync + ExecuteInGameThread
--     tick protected by busy re-entrancy flag, zero-scan GameViewport/World guard,
--     UE 5.1 RF_MirroredGarbage / destruction flag validation, and pcall wrappers.
--   * Native UE 5.1 RF_MarkAsRootSet UPROPERTY pinning for imported UTexture2D icons
--     so UE5's ~60 s C++ Garbage Collector never evicts or invalidates brush textures.
--   * Native UMG RenderTarget injection across ALL active MapRenderer_BP_C
--     instances so 3D diegetic paper floor flips render seamlessly with zero
--     projection drift under camera pan, focal-length zoom, and flashlight.
--   * Strictly per-save-slot state synchronization (never touches global UcaSave.sav).
-- ============================================================================

local MOD_TAG = "[SH2InteractiveMap]"

-- ----------------------------------------------------------------------------
-- 1. Dynamic Mod Path Resolution (Zero Hardcoded Paths)
-- ----------------------------------------------------------------------------
local RAW_SOURCE = ""

local function file_exists(p)
    local f = io.open(p, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

local function is_abs_path(p)
    return p:match("^%a:/") ~= nil or p:sub(1, 2) == "//" or p:sub(1, 1) == "/"
end

-- UE's file import (ImportFileAsTexture2D) does NOT resolve paths relative to the Lua cwd,
-- so the mod root MUST be an absolute path with forward slashes and no leading '@'.
local function resolve_paths()
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    RAW_SOURCE = src
    if src:sub(1, 1) == "@" then
        src = src:sub(2)
    end
    src = src:gsub("\\", "/")
    local scripts_dir = src:match("^(.*)/[^/]+$")
    if not scripts_dir or scripts_dir == "" then
        scripts_dir = "Mods/SH2InteractiveMap/Scripts"
    end

    if not is_abs_path(scripts_dir) then
        local bases = {}
        pcall(function()
            local dirs = IterateGameDirectories()
            local w = dirs and dirs.Game and dirs.Game.Binaries and dirs.Game.Binaries.Win64
            if w and w.__absolute_path then
                local b = tostring(w.__absolute_path):gsub("\\", "/"):gsub("/+$", "")
                bases[#bases + 1] = b
            end
        end)
        -- Also extract absolute ue4ss / Mods base paths directly from package.path (zero subprocesses)
        if type(package) == "table" and type(package.path) == "string" then
            for entry in package.path:gmatch("[^;]+") do
                local norm = entry:gsub("\\", "/")
                local ue_root = norm:match("^([%a]:/.+)/Mods/")
                if ue_root then
                    bases[#bases + 1] = ue_root
                end
            end
        end
        local picked = nil
        local rel_clean = scripts_dir:gsub("^%./+", "")
        for _, b in ipairs(bases) do
            for _, prefix in ipairs({ "/", "/ue4ss/" }) do
                local cand = b .. prefix .. rel_clean
                if not picked and file_exists(cand .. "/main.lua") then
                    picked = cand
                end
            end
        end
        if picked then
            scripts_dir = picked
        end
    end

    local mod_root = scripts_dir:match("^(.*)/[Ss]cripts$") or (scripts_dir .. "/..")
    return mod_root, scripts_dir, mod_root .. "/Assets", mod_root .. "/config.ini"
end

local MOD_ROOT, SCRIPTS_DIR, ASSETS_DIR, CONFIG_PATH = resolve_paths()

local ICON_FILES = {
    memo = ASSETS_DIR .. "/icon_memo.png",
    photo = ASSETS_DIR .. "/icon_photo.png",
    glimpse = ASSETS_DIR .. "/icon_glimpse.png",
    ending = ASSETS_DIR .. "/icon_ending.png",
    key = ASSETS_DIR .. "/icon_key.png",
    collected_overlay = ASSETS_DIR .. "/icon_collected_overlay.png",
    -- v1.0.4 thematic Ending / NG+ icons (cat stays "ending"; picked via marker.icon)
    chainsaw = ASSETS_DIR .. "/icon_chainsaw.png",
    ending_rebirth = ASSETS_DIR .. "/icon_ending_rebirth.png",
    ending_dog = ASSETS_DIR .. "/icon_ending_dog.png",
    ending_bliss = ASSETS_DIR .. "/icon_ending_bliss.png",
    ending_stillness = ASSETS_DIR .. "/icon_ending_stillness.png",
    ending_ufo_gem = ASSETS_DIR .. "/icon_ending_ufo_gem.png",
    ending_ufo_spot = ASSETS_DIR .. "/icon_ending_ufo_spot.png",
}

-- Built-in distinct default tints per thematic icon (override with color_<icon> in config.ini;
-- anything missing falls back to color_ending_item)
local ICON_DEFAULT_COLORS = {
    chainsaw = { R = 1.00, G = 0.55, B = 0.10, A = 0.97 },
    ending_rebirth = { R = 1.00, G = 0.36, B = 0.38, A = 0.98 },
    ending_dog = { R = 0.95, G = 0.78, B = 0.35, A = 0.96 },
    ending_bliss = { R = 0.99, G = 0.55, B = 0.80, A = 0.96 },
    ending_stillness = { R = 0.45, G = 0.65, B = 1.00, A = 0.96 },
    ending_ufo_gem = { R = 0.20, G = 0.95, B = 0.95, A = 0.96 },
    ending_ufo_spot = { R = 0.55, G = 1.00, B = 0.40, A = 0.96 },
}

local CATEGORY_ZORDER = {
    key = 10,
    memo = 12,
    photo = 14,
    glimpse = 16,
    ending = 18,
}

-- Forbidden keys reserved by ConsoleEnablerMod
local FORBIDDEN_KEYS = {
    F10 = true,
    TILDE = true,
    OEM_3 = true,
    BACKTICK = true,
    GRAVE = true,
    ["`"] = true,
    ["~"] = true,
}

-- ----------------------------------------------------------------------------
-- 2. Default Configuration & Robust config.ini Parser
-- ----------------------------------------------------------------------------
local function default_config()
    return {
        show_memos = true,
        show_strange_photos = true,
        show_glimpses = true,
        show_ending_items = true,
        hide_ng_plus_items_on_first_run = true,
        show_key_items = false,
        show_auxiliary_notes = false,
        collected_mode = "hide",
        collected_opacity_scale = 0.48,
        marker_size = 42.0,
        clamp_offsheet_markers = true,
        color_memo = { R = 0.98, G = 0.88, B = 0.48, A = 0.96 },
        color_strange_photo = { R = 0.38, G = 0.84, B = 0.96, A = 0.96 },
        color_glimpse = { R = 0.78, G = 0.54, B = 0.98, A = 0.96 },
        color_ending_item = { R = 0.98, G = 0.42, B = 0.28, A = 0.96 },
        color_key_item = { R = 0.52, G = 0.92, B = 0.58, A = 0.96 },
        color_collected_overlay = { R = 0.88, G = 0.16, B = 0.14, A = 0.94 },
        toggle_markers_key = "F7",
        reload_config_key = "F8",
        read_save_uca_blob = false,
        debug_logging = false,
    }
end

local S = {
    cfg = default_config(),
    busy = false,
    pending_toggle = false,
    pending_reload = false,
    markers_hidden = false,
    was_map_open = false,
    tick_counter = 0,
    state_rev = 1,
    config_rev = 1,
    bound_keys = {},
    notes = {},
    force_status = false,

    -- Imported UTexture2D assets + native RootSet UImage UPROPERTY pins against UE5 C++ GC
    textures = {},
    texture_pins = {},
    textures_rooted = true,
    pin_logged = false,

    -- Cached engine / static UObject references (re-validated via UE5 flag-aware valid() before every use)
    engine_obj = nil,
    transient_pkg = nil,
    umg_canvas_cls = nil,
    umg_image_cls = nil,
    kismet_render_lib = nil,
    custom_save_statics = nil,
    fx_finished_fname = nil,

    -- Active injected map sheets keyed by CurrentMapWidget:GetAddress()
    sheets = {},

    -- Strictly per-save-slot state caches (wiped on save switch / reload / new game / world change)
    session = {
        world_addr = 0,
        player_addr = 0,
        items_addr = 0,
        save_addr = 0,
        playthrough_sig = "",
        body_crc = 0,
        skip_count = -1,
        memo_count = -1,
    },
    is_ng_plus = false,
    collected_rows = {},
    uca_glimpse_ids = {},
    uca_blob_sig = "",
    viewed_glimpse_guids = {},
    viewed_glimpse_ids = {},
    saved_guid_cache = {},
    completed_ufos = {},
    completed_actor_classes = {},
    uca_blob_checked_addr = 0,
    last_state_fingerprint = "",
}

local function log_info(msg)
    print(string.format("%s %s\n", MOD_TAG, tostring(msg)))
end

local function log_debug(msg)
    if S.cfg and S.cfg.debug_logging then
        print(string.format("%s [DBG] %s\n", MOD_TAG, tostring(msg)))
    end
end

local function log_error(msg)
    print(string.format("%s [ERR] %s\n", MOD_TAG, tostring(msg)))
end

-- One-shot diagnostic: prints only when debug_logging = true AND the message for this key changed.
local function note_once(key, msg)
    if not (S.cfg and S.cfg.debug_logging) then return end
    if S.notes[key] == msg then return end
    S.notes[key] = msg
    print(string.format("%s [DIAG] %s\n", MOD_TAG, tostring(msg)))
end

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function clamp_num(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function strip_inline_comment(val, allow_leading_hash_hex)
    -- Strip ';' comments unconditionally; strip '#' comments unless part of a leading #RRGGBB hex literal
    local semi = val:find(";", 1, true)
    if semi then
        val = val:sub(1, semi - 1)
    end
    local start_pos = 1
    if allow_leading_hash_hex and trim(val):sub(1, 1) == "#" then
        start_pos = 2
    end
    local hash = val:find("#", start_pos, true)
    if hash then
        val = val:sub(1, hash - 1)
    end
    val = trim(val)
    if (#val >= 2) and ((val:sub(1, 1) == '"' and val:sub(-1) == '"') or (val:sub(1, 1) == "'" and val:sub(-1) == "'")) then
        val = trim(val:sub(2, -2))
    end
    return val
end

local function parse_bool(v)
    local lv = v:lower()
    if lv == "true" or lv == "1" or lv == "yes" or lv == "on" then return true end
    if lv == "false" or lv == "0" or lv == "no" or lv == "off" then return false end
    return nil
end

local function parse_rgba(v)
    if v:sub(1, 1) == "#" then
        local hex = v:sub(2)
        if #hex == 6 or #hex == 8 then
            local r = tonumber(hex:sub(1, 2), 16)
            local g = tonumber(hex:sub(3, 4), 16)
            local b = tonumber(hex:sub(5, 6), 16)
            local a = (#hex == 8) and tonumber(hex:sub(7, 8), 16) or 255
            if r and g and b and a then
                return { R = r / 255.0, G = g / 255.0, B = b / 255.0, A = a / 255.0 }
            end
        end
        return nil
    end

    local nums = {}
    for tok in v:gmatch("[-+]?%d*%.?%d+") do
        local n = tonumber(tok)
        if n then nums[#nums + 1] = n end
    end
    if #nums < 3 then return nil end
    local r, g, b = nums[1], nums[2], nums[3]
    local a = nums[4]
    local use_255 = (r > 1.0 or g > 1.0 or b > 1.0 or (a and a > 1.0))
    if use_255 then
        r = r / 255.0
        g = g / 255.0
        b = b / 255.0
        a = (a ~= nil) and (a / 255.0) or 1.0
    else
        a = (a ~= nil) and a or 1.0
    end
    return {
        R = clamp_num(r, 0.0, 1.0),
        G = clamp_num(g, 0.0, 1.0),
        B = clamp_num(b, 0.0, 1.0),
        A = clamp_num(a, 0.0, 1.0),
    }
end

local function sanitize_key_name(raw_key, fallback)
    local k = trim(raw_key):upper()
    if k == "" then return fallback end
    if FORBIDDEN_KEYS[k] then
        log_error(string.format("Key '%s' is reserved by ConsoleEnablerMod; falling back to '%s'", raw_key, fallback))
        return fallback
    end
    return k
end

local BOOL_KEYS = {
    show_memos = true,
    show_strange_photos = true,
    show_glimpses = true,
    show_ending_items = true,
    hide_ng_plus_items_on_first_run = true,
    show_key_items = true,
    show_auxiliary_notes = true,
    clamp_offsheet_markers = true,
    read_save_uca_blob = true,
    debug_logging = true,
}

local COLOR_KEYS = {
    color_chainsaw = true,
    color_ending_rebirth = true,
    color_ending_dog = true,
    color_ending_bliss = true,
    color_ending_stillness = true,
    color_ending_ufo_gem = true,
    color_ending_ufo_spot = true,
    color_memo = true,
    color_strange_photo = true,
    color_glimpse = true,
    color_ending_item = true,
    color_key_item = true,
    color_collected_overlay = true,
}

local function parse_config_text(text)
    local cfg = default_config()
    if not text or text == "" then return cfg end

    for raw_line in text:gmatch("[^\r\n]+") do
        local line = trim(raw_line)
        if line ~= "" and line:sub(1, 1) ~= ";" and line:sub(1, 1) ~= "#" and line:sub(1, 1) ~= "[" then
            local k, raw_v = line:match("^([%w_]+)%s*=%s*(.*)$")
            if k and raw_v then
                k = k:lower()
                local is_color = COLOR_KEYS[k] == true
                local v = strip_inline_comment(raw_v, is_color)
                if BOOL_KEYS[k] then
                    local b = parse_bool(v)
                    if b ~= nil then cfg[k] = b end
                elseif is_color then
                    local c = parse_rgba(v)
                    if c then cfg[k] = c end
                elseif k == "marker_size" then
                    local n = tonumber(v)
                    if n then cfg.marker_size = clamp_num(n, 12.0, 160.0) end
                elseif k == "collected_opacity_scale" then
                    local n = tonumber(v)
                    if n then cfg.collected_opacity_scale = clamp_num(n, 0.05, 1.0) end
                elseif k == "collected_mode" then
                    local cm = v:lower()
                    if cm == "hide" or cm == "show_collected" then
                        cfg.collected_mode = cm
                    end
                elseif k == "toggle_markers_key" then
                    cfg.toggle_markers_key = sanitize_key_name(v, "F7")
                elseif k == "reload_config_key" then
                    cfg.reload_config_key = sanitize_key_name(v, "F8")
                end
            end
        end
    end

    if cfg.toggle_markers_key == cfg.reload_config_key then
        log_error("toggle_markers_key and reload_config_key cannot be identical; resetting reload_config_key to F8")
        cfg.reload_config_key = (cfg.toggle_markers_key == "F8") and "F9" or "F8"
    end
    return cfg
end

local function load_config_file()
    local f = io.open(CONFIG_PATH, "r")
    if not f then
        log_error("config.ini not found at " .. tostring(CONFIG_PATH) .. " (using defaults)")
        S.cfg = default_config()
        return false
    end
    local content = f:read("*a")
    f:close()
    S.cfg = parse_config_text(content)
    return true
end

-- Load compiled collectible database (zero external JSON dependencies)
local ok_data, Data = pcall(dofile, SCRIPTS_DIR .. "/collectibles_data.lua")
if not ok_data or type(Data) ~= "table" or type(Data.by_widget) ~= "table" then
    log_error("Failed to load collectibles_data.lua: " .. tostring(Data))
    return
end

-- Normalize any signed/unsigned 32-bit FGuid component to canonical unsigned uint32 (0..0xFFFFFFFF)
-- so UE4SS signed int32 FGuid fields and raw unsigned uint32 values always match 1-to-1.
local function norm_u32(v)
    local n = tonumber(v) or 0
    return math.floor(n) & 0xFFFFFFFF
end

local function guid_u32_key(a, b, c, d)
    return string.format("%08X-%08X-%08X-%08X", norm_u32(a), norm_u32(b), norm_u32(c), norm_u32(d))
end

-- Pre-index all 26 Glimpse markers by normalized unsigned (A, B, C, D) FGuid key for O(1) GlimpsesOfPast lookup
local GLIMPSE_BY_U32_KEY = {}
for _, sheet in pairs(Data.by_widget) do
    if not sheet.is_mirror and type(sheet.markers) == "table" then
        for _, m in ipairs(sheet.markers) do
            if m.cat == "glimpse" and type(m.guid_struct) == "table" then
                local gkey = guid_u32_key(m.guid_struct.A, m.guid_struct.B, m.guid_struct.C, m.guid_struct.D)
                local bucket = GLIMPSE_BY_U32_KEY[gkey]
                if not bucket then
                    bucket = {}
                    GLIMPSE_BY_U32_KEY[gkey] = bucket
                end
                bucket[#bucket + 1] = m.id
            end
        end
    end
end

-- ----------------------------------------------------------------------------
-- 3. Safe UE 5.1 + UE4SS UObject Validation & Reflection Helpers
-- ----------------------------------------------------------------------------
-- UE 5.1 EObjectFlags bitmask rejecting mid-load, destroying, and GC-collected objects:
--   RF_NeedInitialization (0x00000200) | RF_NeedLoad (0x00000400) | RF_NeedPostLoad (0x00001000)
--   RF_BeginDestroyed     (0x00008000) | RF_FinishDestroyed (0x00010000)
--   RF_MirroredGarbage    (0x40000000) -> UE 5.0+ mirror of EInternalObjectFlags::Garbage
local DEAD_OBJECT_FLAGS = 0x40019600
-- UE4SS EInternalObjectFlags bitmask: Unreachable (0x10000000) | PendingKill (0x20000000)
local DEAD_INTERNAL_FLAGS = 0x30000000
local RF_MARK_ROOTSET = (type(EObjectFlags) == "table" and tonumber(EObjectFlags.RF_MarkAsRootSet)) or 0x00000080
local INT_ROOTSET_FLAG = (type(EInternalObjectFlags) == "table" and tonumber(EInternalObjectFlags.RootSet)) or 0x40000000

local function valid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    if not (ok and v == true) then return false end
    local ok_f, dead_f = pcall(function() return o:HasAnyFlags(DEAD_OBJECT_FLAGS) end)
    if ok_f and dead_f == true then return false end
    local ok_i, dead_i = pcall(function() return o:HasAnyInternalFlags(DEAD_INTERNAL_FLAGS) end)
    if ok_i and dead_i == true then return false end
    return true
end

local function is_healthy_texture(tex)
    if not valid(tex) then return false end
    local ok, sx, sy = pcall(function()
        return tex:Blueprint_GetSizeX(), tex:Blueprint_GetSizeY()
    end)
    return ok and type(sx) == "number" and sx > 0 and type(sy) == "number" and sy > 0
end

local function get_addr(o)
    if not valid(o) then return 0 end
    local ok, a = pcall(function() return o:GetAddress() end)
    return (ok and type(a) == "number") and a or 0
end

local function fname_str(v)
    if v == nil then return "" end
    if type(v) == "userdata" then
        local ok_g, inner = pcall(function() return v.get and v:get() or v end)
        if ok_g and inner ~= nil then v = inner end
        local ok_s, s = pcall(function() return v.ToString and v:ToString() or tostring(v) end)
        if ok_s and type(s) == "string" then return s end
    end
    return tostring(v)
end

local function get_class_short_name(obj)
    if not valid(obj) then return nil end
    local cls = nil
    local ok_c = pcall(function() cls = obj:GetClass() end)
    if not (ok_c and valid(cls)) then return nil end

    local short = nil
    pcall(function()
        local fn = cls:GetFName()
        if fn and fn.ToString then
            short = fn:ToString()
        end
    end)
    if short and short ~= "" and short ~= "None" then
        return short
    end

    local full = nil
    pcall(function() full = cls:GetFullName() end)
    if type(full) == "string" then
        return full:match("([^%.%s/]+)$")
    end
    return nil
end

-- ----------------------------------------------------------------------------
-- 4. Loading-Screen & Level-Transition Gameplay Safety Guard
-- ----------------------------------------------------------------------------
local function full_name(o)
    if not valid(o) then return "invalid" end
    local ok, r = pcall(function() return o:GetFullName() end)
    return ok and tostring(r) or "?"
end

local function is_live_player_actor(cand)
    if not valid(cand) then return false end
    local destroying = false
    pcall(function() destroying = (cand.bActorIsBeingDestroyed == true) end)
    if destroying then return false end
    local cls = get_class_short_name(cand) or ""
    if not cls:find("SHCharacterPlay", 1, true) then return false end
    local fn = full_name(cand)
    if fn:find("Default__", 1, true) then return false end
    local rc_ok, items_ok = false, false
    pcall(function()
        rc_ok = valid(cand.RootComponent)
        items_ok = valid(cand.Items)
    end)
    return rc_ok and items_ok
end

local function get_active_gameplay_context()
    -- 1. Verify Engine -> GameViewport -> World are initialized and live (zero GUObjectArray scan once Engine is cached)
    if not valid(S.engine_obj) then
        pcall(function() S.engine_obj = FindFirstOf("Engine") end)
    end
    if not valid(S.engine_obj) then
        return nil, nil, nil
    end

    local viewport, world = nil, nil
    pcall(function()
        viewport = S.engine_obj.GameViewport
        if valid(viewport) then
            world = viewport.World
        end
    end)
    if not (valid(viewport) and valid(world)) then
        note_once("guard", "guard: GameViewport or World invalid (boot/transition) - skipping tick")
        return nil, nil, nil
    end

    local wname = full_name(world)
    if wname:find("MainMenu", 1, true) or wname:find("Startup", 1, true) or wname:find("Intro", 1, true) then
        note_once("guard", "guard: non-gameplay world (" .. wname .. ") - skipping tick")
        return nil, nil, nil
    end

    -- 2. Fast zero-scan path: traverse GameInstance -> LocalPlayers[1] -> PlayerController -> Pawn
    local player = nil
    local is_menu_pc = false
    pcall(function()
        local gi = viewport.GameInstance
        if valid(gi) and gi.LocalPlayers then
            local n = #gi.LocalPlayers
            if type(n) == "number" and n >= 1 then
                local lp = gi.LocalPlayers[1]
                if valid(lp) and valid(lp.PlayerController) then
                    local pc = lp.PlayerController
                    local pc_destroying = false
                    pcall(function() pc_destroying = (pc.bActorIsBeingDestroyed == true) end)
                    if not pc_destroying then
                        local pc_cls = get_class_short_name(pc) or ""
                        if pc_cls:find("Menu", 1, true) then
                            is_menu_pc = true
                        else
                            local pawn = pc.Pawn
                            if is_live_player_actor(pawn) then
                                player = pawn
                            end
                        end
                    end
                end
            end
        end
    end)

    if is_menu_pc then
        note_once("guard", "guard: menu PlayerController active - skipping tick")
        return nil, nil, nil
    end

    -- 3. Safe fallback (only inside an active non-menu World): locate live SHCharacterPlay_BP_C
    if not valid(player) then
        pcall(function()
            local all_p = FindAllOf("SHCharacterPlay_BP_C")
            if all_p then
                for i = #all_p, 1, -1 do
                    local cand = all_p[i]
                    if is_live_player_actor(cand) then
                        player = cand
                        break
                    end
                end
            end
        end)
    end

    if not valid(player) then
        note_once("guard", "guard: no live SHCharacterPlay_BP_C (title/loading) - skipping tick")
        return nil, nil, nil
    end

    local items = nil
    pcall(function() items = player.Items end)
    if not valid(items) then
        note_once("guard", "guard: player found but player.Items invalid - skipping tick")
        return nil, nil, nil
    end

    note_once("guard", "guard: OK player=" .. full_name(player))
    return world, player, items
end

-- ----------------------------------------------------------------------------
-- 5. Per-Save Dynamic State Synchronization (Strictly Scoped to Active Save)
-- ----------------------------------------------------------------------------
local function release_transient_map_objects()
    S.sheets = {}
    if not S.textures_rooted then
        S.textures = {}
        S.texture_pins = {}
    end
end

local function reset_session_caches(reason)
    S.is_ng_plus = false
    S.collected_rows = {}
    S.uca_glimpse_ids = {}
    S.uca_blob_sig = ""
    S.viewed_glimpse_guids = {}
    S.viewed_glimpse_ids = {}
    S.saved_guid_cache = {}
    S.completed_ufos = {}
    S.completed_actor_classes = {}
    S.uca_blob_checked_addr = 0
    S.last_state_fingerprint = ""
    S.custom_save_statics = nil
    S.kismet_render_lib = nil
    S.umg_canvas_cls = nil
    S.umg_image_cls = nil
    release_transient_map_objects()
    S.state_rev = S.state_rev + 1
    log_debug("Wiped per-save session caches (" .. tostring(reason) .. ")")
end

local function find_active_save_game()
    local cgd = nil
    pcall(function()
        local prov = FindFirstOf("SaveProvider")
        if not valid(prov) then
            local sm = FindFirstOf("SaveManager")
            if valid(sm) then prov = sm._Provider end
        end
        if valid(prov) and valid(prov.CurrentGameData) then
            cgd = prov.CurrentGameData
        end
    end)
    return cgd
end

local function read_active_save_identity()
    local save_addr, pt_sig, crc = 0, "", 0
    local cgd = find_active_save_game()
    if valid(cgd) then
        save_addr = get_addr(cgd)
        pcall(function()
            local g = cgd.PlaythroughId
            if g then
                pt_sig = guid_u32_key(g.A, g.B, g.C, g.D)
            end
        end)
        pcall(function() crc = norm_u32(cgd.BodyDataCrc) end)
    end
    return save_addr, pt_sig, crc
end

local function check_session_continuity(world, player, items)
    local w_addr = get_addr(world)
    local p_addr = get_addr(player)
    local i_addr = get_addr(items)
    local save_addr, pt_sig, crc = read_active_save_identity()

    local skip_num = -1
    pcall(function() skip_num = items.SkipInvestigationItems:GetArrayNum() end)

    local sess = S.session
    local changed = false
    local reason = ""

    if sess.world_addr ~= 0 and w_addr ~= 0 and w_addr ~= sess.world_addr then
        changed, reason = true, "UWorld instance changed"
    elseif sess.player_addr ~= 0 and p_addr ~= sess.player_addr then
        changed, reason = true, "player actor instance changed"
    elseif sess.items_addr ~= 0 and i_addr ~= sess.items_addr then
        changed, reason = true, "items component changed"
    elseif sess.save_addr ~= 0 and save_addr ~= 0 and save_addr ~= sess.save_addr then
        changed, reason = true, "CurrentGameData save object changed"
    elseif sess.playthrough_sig ~= "" and pt_sig ~= "" and pt_sig ~= sess.playthrough_sig then
        changed, reason = true, "PlaythroughId changed"
    elseif sess.skip_count >= 0 and skip_num >= 0 and skip_num < sess.skip_count then
        changed, reason = true, "SkipInvestigationItems count decreased (earlier save loaded)"
    end

    if changed then
        reset_session_caches(reason)
    end

    if w_addr ~= 0 then sess.world_addr = w_addr end
    sess.player_addr = p_addr
    sess.items_addr = i_addr
    if save_addr ~= 0 then sess.save_addr = save_addr end
    if pt_sig ~= "" then sess.playthrough_sig = pt_sig end
    if crc ~= 0 and crc ~= sess.body_crc then
        -- Force re-parse of CurrentGameData.Blobs["UcaSave"] after any autosave or Red Square save!
        S.uca_blob_sig = ""
        sess.body_crc = crc
    end
    if skip_num >= 0 then sess.skip_count = skip_num end
end

local function scan_live_glimpses_and_focusables()
    local newly_viewed = 0

    -- 1. Live streamed Glimpses of the Past (checks bHasFXesFinished and SHFocusable.bIsCompleted)
    for _, cls_name in ipairs(Data.glimpse_actor_classes) do
        pcall(function()
            local actors = FindAllOf(cls_name)
            if not actors then return end
            for _, g in ipairs(actors) do
                if valid(g) then
                    local done = false
                    pcall(function()
                        if g.bHasFXesFinished == true then done = true end
                    end)
                    if not done then
                        pcall(function()
                            if valid(g.SHFocusable) and g.SHFocusable.bIsCompleted == true then
                                done = true
                            end
                        end)
                    end
                    if done then
                        local g_cls = get_class_short_name(g) or cls_name
                        local gx, gy = nil, nil
                        pcall(function()
                            local loc = g:K2_GetActorLocation()
                            gx, gy = loc.X, loc.Y
                        end)
                        -- Match against our 26 Glimpse entries by actor_class and XY proximity
                        for _, sheet in pairs(Data.by_widget) do
                            if not sheet.is_mirror then
                                for _, m in ipairs(sheet.markers) do
                                    if m.cat == "glimpse" then
                                        local cls_match = (m.actor_class == g_cls)
                                        local pos_match = false
                                        if gx and gy then
                                            local dx, dy = gx - m.x, gy - m.y
                                            pos_match = (dx * dx + dy * dy) <= (450.0 * 450.0)
                                        end
                                        if (cls_match and (pos_match or not gx)) or pos_match then
                                            if not S.viewed_glimpse_ids[m.id] then
                                                S.viewed_glimpse_ids[m.id] = true
                                                if m.guid then S.viewed_glimpse_guids[m.guid] = true end
                                                newly_viewed = newly_viewed + 1
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end)
    end

    return newly_viewed
end

local function get_cached_prop_fname(prop_name)
    if prop_name == "bHasFXesFinished" and S.fx_finished_fname ~= nil then
        return S.fx_finished_fname
    end
    local fn = nil
    pcall(function()
        if type(EFindName) == "table" and EFindName.FNAME_Find ~= nil then
            fn = FName(prop_name, EFindName.FNAME_Find)
        else
            fn = FName(prop_name)
        end
    end)
    if fn == nil then
        pcall(function() fn = FName(prop_name) end)
    end
    if prop_name == "bHasFXesFinished" and fn ~= nil then
        S.fx_finished_fname = fn
    end
    return fn
end

local function query_saved_actor_bool(world_ctx, guid_key, guid_struct, prop_name)
    if not guid_key or not guid_struct then return false end
    local cache_key = guid_key .. ":" .. prop_name
    local cached = S.saved_guid_cache[cache_key]
    if cached ~= nil then
        return cached == true
    end
    if not valid(S.custom_save_statics) then
        pcall(function()
            S.custom_save_statics = StaticFindObject("/Script/SHProto.Default__SHCustomSaveStatics")
        end)
    end
    local css = S.custom_save_statics
    if not (valid(css) and valid(world_ctx)) then return false end
    local fn = get_cached_prop_fname(prop_name)
    if fn == nil then return false end

    local found_true = false
    pcall(function()
        local gcopy = {
            A = guid_struct.A or 0,
            B = guid_struct.B or 0,
            C = guid_struct.C or 0,
            D = guid_struct.D or 0,
        }
        local out_ok = {}
        local out_val = {}
        local r1, r2 = css:FetchActorSavedPropertyBoolValue(world_ctx, gcopy, fn, out_ok, out_val)
        local ok_flag = (out_ok[1] == true) or (r1 == true)
        local val_flag = (out_val[1] == true) or (r2 == true)
        if ok_flag and val_flag then
            found_true = true
        end
    end)

    S.saved_guid_cache[cache_key] = found_true
    return found_true
end

local function read_u32_le(bytes, pos)
    local b0 = bytes[pos] or 0
    local b1 = bytes[pos + 1] or 0
    local b2 = bytes[pos + 2] or 0
    local b3 = bytes[pos + 3] or 0
    return (b0 + (b1 << 8) + (b2 << 16) + (b3 << 24)) & 0xFFFFFFFF
end

local function read_ascii_tag(bytes, pos, len)
    local chars = {}
    for i = 0, len - 1 do
        local b = bytes[pos + i]
        if not b then return "" end
        chars[i + 1] = string.char(b & 0xFF)
    end
    return table.concat(chars)
end

local function parse_glimpses_of_past_from_uca_bytes(bytes, out_ids)
    local n = #bytes
    if n < 16 then return false end

    -- Structured FAchievementsGameSaveData binary parser:
    --   "GHCA" (4B) + Version (4B)
    --   "TNI_" (4B) + IntCount (4B) + [ FString Name + uint32 Val ] * IntCount
    --   "TLF_" (4B) + FltCount (4B) + [ FString Name + float  Val ] * FltCount
    --   "LOC_" (4B) + ColCount (4B) + [ FString Name + uint32 GuidCount + FGuid[GuidCount] ] * ColCount
    --     where CollectionCounters contains WoodsideBalloons, SeenEndings, and GlimpsesOfPast (TArray<FGuid>).
    local parsed_structured = false
    if read_ascii_tag(bytes, 1, 4) == "GHCA" then
        local pos = 9
        if pos + 7 <= n and read_ascii_tag(bytes, pos, 4) == "TNI_" then
            local cnt = read_u32_le(bytes, pos + 4)
            pos = pos + 8
            for _ = 1, cnt do
                if pos + 3 > n or cnt > 512 then pos = n + 1; break end
                local slen = read_u32_le(bytes, pos)
                if slen < 1 or slen > 128 or (pos + 4 + slen + 4 - 1) > n then pos = n + 1; break end
                pos = pos + 4 + slen + 4
            end
        end
        if pos + 7 <= n and read_ascii_tag(bytes, pos, 4) == "TLF_" then
            local cnt = read_u32_le(bytes, pos + 4)
            pos = pos + 8
            for _ = 1, cnt do
                if pos + 3 > n or cnt > 512 then pos = n + 1; break end
                local slen = read_u32_le(bytes, pos)
                if slen < 1 or slen > 128 or (pos + 4 + slen + 4 - 1) > n then pos = n + 1; break end
                pos = pos + 4 + slen + 4
            end
        end
        if pos + 7 <= n and read_ascii_tag(bytes, pos, 4) == "LOC_" then
            local ccnt = read_u32_le(bytes, pos + 4)
            pos = pos + 8
            for _ = 1, ccnt do
                if pos + 3 > n or ccnt > 64 then break end
                local slen = read_u32_le(bytes, pos)
                pos = pos + 4
                if slen < 1 or slen > 128 or (pos + slen + 4 - 1) > n then break end
                local cname = (slen > 1) and read_ascii_tag(bytes, pos, slen - 1) or ""
                pos = pos + slen
                local gcnt = read_u32_le(bytes, pos)
                pos = pos + 4
                if gcnt > 256 or (pos + gcnt * 16 - 1) > n then break end
                if cname == "GlimpsesOfPast" then
                    parsed_structured = true
                    for gi = 0, gcnt - 1 do
                        local gp = pos + gi * 16
                        local gkey = guid_u32_key(
                            read_u32_le(bytes, gp),
                            read_u32_le(bytes, gp + 4),
                            read_u32_le(bytes, gp + 8),
                            read_u32_le(bytes, gp + 12)
                        )
                        local matched_ids = GLIMPSE_BY_U32_KEY[gkey]
                        if matched_ids then
                            for mi = 1, #matched_ids do
                                out_ids[matched_ids[mi]] = true
                            end
                        end
                    end
                end
                pos = pos + gcnt * 16
            end
        end
    end

    if parsed_structured then
        return true
    end

    -- Safe fallback scan if header sections ever change: locate FString "GlimpsesOfPast\0" (len = 15) + TArray<FGuid>
    local target = "GlimpsesOfPast"
    local tlen = #target
    for p = 5, n - (tlen + 5) do
        if bytes[p] == 71 and bytes[p + tlen] == 0 and read_u32_le(bytes, p - 4) == (tlen + 1) then
            if read_ascii_tag(bytes, p, tlen) == target then
                local cpos = p + tlen + 1
                local gcnt = read_u32_le(bytes, cpos)
                local gstart = cpos + 4
                if gcnt <= 256 and (gstart + gcnt * 16 - 1) <= n then
                    for gi = 0, gcnt - 1 do
                        local gp = gstart + gi * 16
                        local gkey = guid_u32_key(
                            read_u32_le(bytes, gp),
                            read_u32_le(bytes, gp + 4),
                            read_u32_le(bytes, gp + 8),
                            read_u32_le(bytes, gp + 12)
                        )
                        local matched_ids = GLIMPSE_BY_U32_KEY[gkey]
                        if matched_ids then
                            for mi = 1, #matched_ids do
                                out_ids[matched_ids[mi]] = true
                            end
                        end
                    end
                    return true
                end
            end
        end
    end
    return false
end

local function unwrap_param(x)
    if type(x) == "userdata" then
        local ok, inner = pcall(function() return x:get() end)
        if ok and inner ~= nil then
            return inner
        end
    end
    return x
end

local function extract_fguid_array_into(arr, out_ids)
    if not arr then return false end
    local found_any = false
    pcall(function()
        arr:ForEach(function(_, elem)
            local g = unwrap_param(elem)
            if g then
                local gkey = guid_u32_key(g.A, g.B, g.C, g.D)
                local matched_ids = GLIMPSE_BY_U32_KEY[gkey]
                if matched_ids then
                    found_any = true
                    for mi = 1, #matched_ids do
                        out_ids[matched_ids[mi]] = true
                    end
                end
            end
        end)
    end)
    return found_any
end

local function read_blob_data_bytes(blob_val, cgd_addr, pt_sig, crc, dt_ticks)
    local blob_struct = unwrap_param(blob_val)
    if not blob_struct then return nil end
    local data_arr = nil
    pcall(function() data_arr = blob_struct.Data end)
    if not data_arr then return nil end

    local arr_num = -1
    pcall(function() arr_num = tonumber(data_arr:GetArrayNum()) or -1 end)
    local sig = string.format("%d|%s|%d|%d|%d", cgd_addr, pt_sig, crc, dt_ticks, arr_num)
    if S.uca_blob_sig == sig then
        return false -- unchanged since last parse
    end

    local tmp = {}
    pcall(function()
        data_arr:ForEach(function(_, byte_elem)
            local b = unwrap_param(byte_elem)
            tmp[#tmp + 1] = (tonumber(b) or 0) & 0xFF
        end)
    end)
    if #tmp == 0 and arr_num > 0 then
        pcall(function()
            for bi = 1, arr_num do
                local b = unwrap_param(data_arr[bi])
                tmp[bi] = (tonumber(b) or 0) & 0xFF
            end
        end)
    end
    S.uca_blob_sig = sig
    return tmp
end

local function sync_glimpses_of_past_from_runtime()
    -- Authoritative per-save GlimpsesOfPast reader:
    -- Reads FAchievementsGameSaveData.CollectionCounters["GlimpsesOfPast"] (TArray<FGuid>, stored alongside
    -- WoodsideBalloons and SeenEndings) directly from live SaveProvider.CurrentGameData.Blobs["UcaSave"].
    -- Never reads global UcaSave.sav / UAchievementsSaveObject (which aggregates across all playthroughs).
    pcall(function()
        local cgd = find_active_save_game()
        if not valid(cgd) then return end
        local cgd_addr = get_addr(cgd)
        if cgd_addr == 0 then return end

        local crc = 0
        local pt_sig = ""
        local dt_ticks = 0
        pcall(function() crc = norm_u32(cgd.BodyDataCrc) end)
        pcall(function()
            local g = cgd.PlaythroughId
            if g then pt_sig = guid_u32_key(g.A, g.B, g.C, g.D) end
        end)
        pcall(function()
            local dt = cgd.DateTime
            if dt then dt_ticks = tonumber(dt.Ticks) or 0 end
        end)

        local blobs = nil
        pcall(function() blobs = cgd.Blobs end)
        if not blobs then return end

        local uca_bytes = nil

        -- Primary lookup: iterate TMap<FName, FBinaryBlob> via ForEach
        pcall(function()
            blobs:ForEach(function(k, v)
                if uca_bytes ~= nil then return end
                if fname_str(k) == "UcaSave" then
                    uca_bytes = read_blob_data_bytes(v, cgd_addr, pt_sig, crc, dt_ticks)
                end
            end)
        end)

        -- Secondary fallback: direct FName key lookup on TMap
        if uca_bytes == nil then
            pcall(function()
                local uca_fn = get_cached_prop_fname("UcaSave")
                if uca_fn ~= nil then
                    local found_v = blobs:Find(uca_fn)
                    if found_v ~= nil then
                        uca_bytes = read_blob_data_bytes(found_v, cgd_addr, pt_sig, crc, dt_ticks)
                    end
                end
            end)
        end
        if uca_bytes == nil then
            pcall(function()
                local uca_fn = get_cached_prop_fname("UcaSave")
                if uca_fn ~= nil then
                    local found_v = blobs[uca_fn]
                    if found_v ~= nil then
                        uca_bytes = read_blob_data_bytes(found_v, cgd_addr, pt_sig, crc, dt_ticks)
                    end
                end
            end)
        end

        if uca_bytes == false or uca_bytes == nil then
            return
        end

        -- Replace S.uca_glimpse_ids cleanly from current save state (never carries stale GUIDs across reloads/slots)
        local fresh_ids = {}
        local ok_parsed = parse_glimpses_of_past_from_uca_bytes(uca_bytes, fresh_ids)

        -- Optional direct struct reflection fallback if CollectionCounters is ever exposed directly on CurrentGameData
        if not ok_parsed then
            pcall(function()
                local cc = cgd.CollectionCounters
                if cc then
                    cc:ForEach(function(_, elem)
                        local entry = unwrap_param(elem)
                        if entry and fname_str(entry.Name) == "GlimpsesOfPast" then
                            extract_fguid_array_into(entry.Value, fresh_ids)
                        end
                    end)
                end
            end)
        end

        S.uca_glimpse_ids = fresh_ids
        local cnt = 0
        for _ in pairs(fresh_ids) do cnt = cnt + 1 end
        log_debug(string.format("Synced GlimpsesOfPast from live CurrentGameData (%d bytes -> %d collected glimpses)", #uca_bytes, cnt))
    end)
end

local function sync_per_save_state(world, player, items, active_sheet_datas)
    check_session_continuity(world, player, items)

    local rows = {}
    local row_count = 0
    local function add_row(rn)
        if rn and rn ~= "" and rn ~= "None" and not rows[rn] then
            rows[rn] = true
            row_count = row_count + 1
        end
    end

    -- 1. Permanent per-save pickup history (survives key consumption, combining, and Hotel cabinet deposit!)
    pcall(function()
        items.SkipInvestigationItems:ForEach(function(_, elem)
            add_row(fname_str(elem))
        end)
    end)

    -- 2. Currently held inventory items (Quantity > 0)
    pcall(function()
        items.CollectedItems:ForEach(function(_, elem)
            local v = elem:get()
            if v and (tonumber(v.Quantity) or 0) > 0 then
                add_row(fname_str(v.ItemRowName))
            end
        end)
    end)

    -- 3. Per-save MemosItemsPickedUp on active player's StatisticsComponent
    local memo_proc_found = false
    pcall(function()
        local stats = player.StatisticsComponent
        if valid(stats) and stats.OwnedValueProcessors then
            stats.OwnedValueProcessors:ForEach(function(_, elem)
                local proc = elem:get()
                if valid(proc) then
                    local cls = get_class_short_name(proc) or ""
                    if cls:find("ItemsPickedUpStatisticsValueProcessor", 1, true) then
                        memo_proc_found = true
                        proc.MemosItemsPickedUp:ForEach(function(_, me)
                            add_row(fname_str(me))
                        end)
                    end
                end
            end)
        end
    end)

    if not memo_proc_found then
        pcall(function()
            local procs = FindAllOf("SHItemsPickedUpStatisticsValueProcessor")
            if procs then
                local stats_addr = valid(player.StatisticsComponent) and get_addr(player.StatisticsComponent) or 0
                local p_addr = get_addr(player)
                local chosen = nil
                for i = #procs, 1, -1 do
                    local pr = procs[i]
                    if valid(pr) then
                        local out_addr = 0
                        pcall(function() out_addr = get_addr(pr:GetOuter()) end)
                        if (stats_addr ~= 0 and out_addr == stats_addr) or (p_addr ~= 0 and out_addr == p_addr) then
                            chosen = pr
                            break
                        end
                        if not chosen then chosen = pr end
                    end
                end
                if valid(chosen) then
                    chosen.MemosItemsPickedUp:ForEach(function(_, me)
                        add_row(fname_str(me))
                    end)
                end
            end
        end)
    end

    -- 4. New Game+ status on active save slot
    local is_ng = S.is_ng_plus
    pcall(function()
        if not valid(S.custom_save_statics) then
            S.custom_save_statics = StaticFindObject("/Script/SHProto.Default__SHCustomSaveStatics")
        end
        if valid(S.custom_save_statics) then
            is_ng = (S.custom_save_statics:IsNewGamePlus(player) == true)
        end
    end)
    S.is_ng_plus = is_ng

    -- 5. UFO Ending 4 Interaction Spots (NG+-only Blue Gem spots: USHUfoEndingFactor::InteractionToValueMap OR live actors)
    -- Rebuilt fresh from live runtime state each sync so reloads/slot switches never retain stale UFO flags,
    -- while USHUfoEndingFactor::InteractionToValueMap on ASHCharacterPlay.EndingsComponent persists across sublevel unloads.
    local fresh_ufos = {}
    local ufo_count = 0
    if S.is_ng_plus or not S.cfg.hide_ng_plus_items_on_first_run then
        pcall(function()
            local areas = FindAllOf("SHUfoEndingInteractionArea")
            if areas then
                for _, area in ipairs(areas) do
                    if valid(area) then
                        local done = false
                        pcall(function() done = (area:IsCompleted() == true) end)
                        if done then
                            local ctx = tonumber(area.InteractionContext)
                            if ctx and ctx >= 1 and ctx <= 4 then
                                fresh_ufos[ctx] = true
                            end
                        end
                    end
                end
            end
        end)

        pcall(function()
            local end_comp = player.EndingsComponent
            if valid(end_comp) and end_comp.OwnedFactors then
                end_comp.OwnedFactors:ForEach(function(_, elem)
                    local fac = elem:get()
                    if valid(fac) then
                        local cls = get_class_short_name(fac) or ""
                        if cls:find("UfoEndingFactor", 1, true) and type(fac.InteractionToValueMap) == "userdata" then
                            fac.InteractionToValueMap:ForEach(function(k, v)
                                local key_val = unwrap_param(k)
                                local bool_val = unwrap_param(v)
                                if bool_val == true then
                                    local idx = tonumber(key_val)
                                    if idx and idx >= 1 and idx <= 4 then
                                        fresh_ufos[idx] = true
                                    else
                                        local ks = tostring(key_val)
                                        if ks:find("SaulStRoof", 1, true) then fresh_ufos[1] = true
                                        elseif ks:find("RosewaterPark", 1, true) then fresh_ufos[2] = true
                                        elseif ks:find("HotelPier", 1, true) then fresh_ufos[3] = true
                                        elseif ks:find("HotelRoom", 1, true) then fresh_ufos[4] = true
                                        end
                                    end
                                end
                            end)
                        end
                    end
                end)
            end
        end)
    end
    S.completed_ufos = fresh_ufos
    for i = 1, 4 do
        if fresh_ufos[i] then ufo_count = ufo_count + 1 end
    end

    -- 6. Glimpses of the Past: logical OR of authoritative per-save GlimpsesOfPast (CurrentGameData.Blobs["UcaSave"])
    --    AND live streamed actor state (bHasFXesFinished / SHFocusable.bIsCompleted) AND same-chapter saved actor bools
    scan_live_glimpses_and_focusables()
    sync_glimpses_of_past_from_runtime()

    if active_sheet_datas then
        for _, sdata in ipairs(active_sheet_datas) do
            for _, m in ipairs(sdata.markers) do
                if m.cat == "glimpse" and not S.uca_glimpse_ids[m.id] and not S.viewed_glimpse_ids[m.id] and m.guid and m.guid_struct then
                    if S.viewed_glimpse_guids[m.guid] then
                        S.viewed_glimpse_ids[m.id] = true
                    elseif query_saved_actor_bool(player, m.guid, m.guid_struct, "bHasFXesFinished") then
                        S.viewed_glimpse_ids[m.id] = true
                        S.viewed_glimpse_guids[m.guid] = true
                    end
                elseif m.actor_class and (m.aux or m.cat == "memo") and not S.completed_actor_classes[m.actor_class] then
                    -- Check live ReadableFocus / GemstonesPuzzle completion if streamed in
                    pcall(function()
                        local inst = FindFirstOf(m.actor_class)
                        if valid(inst) and valid(inst.SHFocusable) and inst.SHFocusable.bIsCompleted == true then
                            S.completed_actor_classes[m.actor_class] = true
                        end
                    end)
                end
            end
        end
    end

    local merged_glimpses = {}
    for id in pairs(S.uca_glimpse_ids) do
        merged_glimpses[id] = true
    end
    for id in pairs(S.viewed_glimpse_ids) do
        merged_glimpses[id] = true
    end
    local glimpse_count = 0
    for _ in pairs(merged_glimpses) do
        glimpse_count = glimpse_count + 1
    end
    local actor_done_count = 0
    for _ in pairs(S.completed_actor_classes) do
        actor_done_count = actor_done_count + 1
    end

    S.collected_rows = rows

    -- Fingerprint state so we ONLY trigger UMG updates & RequestRedraw when state actually changed!
    local fp = string.format("%d|%s|%d|%d|%d", row_count, tostring(is_ng), ufo_count, glimpse_count, actor_done_count)
    if fp ~= S.last_state_fingerprint then
        S.last_state_fingerprint = fp
        S.state_rev = S.state_rev + 1
        log_debug("Per-save state updated: " .. fp)
    end
end

-- ----------------------------------------------------------------------------
-- 6. Marker Visibility, Layer Filtering, and Collected Evaluation
-- ----------------------------------------------------------------------------
local function is_layer_enabled(m)
    local cfg = S.cfg
    if m.ng_plus and cfg.hide_ng_plus_items_on_first_run and not S.is_ng_plus then
        return false
    end
    -- v1.0.7: NG-only replacement markers (e.g. EcFW_CamperNote) never show in NG+
    if m.ng_only and S.is_ng_plus then
        return false
    end
    local cat = m.cat
    if cat == "memo" then
        if m.aux and not cfg.show_auxiliary_notes then
            return false
        end
        return cfg.show_memos == true
    elseif cat == "photo" then
        return cfg.show_strange_photos == true
    elseif cat == "glimpse" then
        return cfg.show_glimpses == true
    elseif cat == "ending" then
        return cfg.show_ending_items == true
    elseif cat == "key" then
        return cfg.show_key_items == true
    end
    return false
end

local function is_marker_collected(m)
    if m.rows then
        for i = 1, #m.rows do
            if S.collected_rows[m.rows[i]] then
                return true
            end
        end
    end
    if m.cat == "glimpse" then
        if S.uca_glimpse_ids[m.id] then return true end
        if S.viewed_glimpse_ids[m.id] then return true end
        if m.guid and S.viewed_glimpse_guids[m.guid] then return true end
    elseif m.ufo_id then
        if S.completed_ufos[m.ufo_id] then return true end
    end
    if m.actor_class and S.completed_actor_classes[m.actor_class] then
        return true
    end
    return false
end

local function get_category_color(cat, icon)
    local cfg = S.cfg
    if icon and ICON_DEFAULT_COLORS[icon] then
        return cfg["color_" .. icon] or ICON_DEFAULT_COLORS[icon] or cfg.color_ending_item
    end
    if cat == "memo" then return cfg.color_memo
    elseif cat == "photo" then return cfg.color_strange_photo
    elseif cat == "glimpse" then return cfg.color_glimpse
    elseif cat == "ending" then return cfg.color_ending_item
    elseif cat == "key" then return cfg.color_key_item
    end
    return { R = 1.0, G = 1.0, B = 1.0, A = 1.0 }
end

-- ----------------------------------------------------------------------------
-- 7. Verified 2D World-to-Canvas Projection & Native UMG RenderTarget Injection
-- ----------------------------------------------------------------------------
local function read_sheet_calibration(cur)
    if not (valid(cur) and valid(cur.Anchor1) and valid(cur.Anchor2)) then
        return nil
    end
    local s1, s2 = nil, nil
    pcall(function() s1 = cur.Anchor1.Slot; s2 = cur.Anchor2.Slot end)
    if not (valid(s1) and valid(s2)) then
        return nil
    end

    local cal = nil
    pcall(function()
        local w1 = cur.Anchor1WorldPosition
        local w2 = cur.Anchor2WorldPosition
        local c1 = s1:GetPosition()
        local c2 = s2:GetPosition()
        local anc = s1:GetAnchors()
        local host = s1.Parent
        local rot = tonumber(cur.MapRotation) or 0.0
        if w1 and w2 and c1 and c2 and valid(host) then
            cal = {
                w1x = w1.X, w1y = w1.Y,
                w2x = w2.X, w2y = w2.Y,
                c1x = c1.X, c1y = c1.Y,
                c2x = c2.X, c2y = c2.Y,
                rot = rot,
                host = host,
                anchors = {
                    Minimum = { X = anc.Minimum.X, Y = anc.Minimum.Y },
                    Maximum = { X = anc.Maximum.X, Y = anc.Maximum.Y },
                },
            }
        end
    end)
    return cal
end

local function project_world_to_canvas(wx, wy, cal)
    local dx = cal.w2x - cal.w1x
    local dy = cal.w2y - cal.w1y
    local cx = cal.c2x - cal.c1x
    local cy = cal.c2y - cal.c1y
    local qx = wx - cal.w1x
    local qy = wy - cal.w1y

    local rad = math.rad(cal.rot)
    local cr, sr = math.cos(rad), math.sin(rad)

    -- Rotate world vectors by +MapRotation (verified across all 0, +90, -90 deg map widgets)
    local rdx = dx * cr - dy * sr
    local rdy = dx * sr + dy * cr
    local outX, outY

    if math.abs(rdx) > 1.0 and math.abs(rdy) > 1.0 then
        local rqx = qx * cr - qy * sr
        local rqy = qx * sr + qy * cr
        outX = cal.c1x + (rqx / rdx) * cx
        outY = cal.c1y + (rqy / rdy) * cy
    else
        -- Fallback 2D similarity transform if anchors ever share a rotated axis
        local den = dx * dx + dy * dy
        if den < 1e-4 then
            return 0.0, 0.0
        end
        local a = (cx * dx + cy * dy) / den
        local b = (cy * dx - cx * dy) / den
        outX = cal.c1x + a * qx - b * qy
        outY = cal.c1y + b * qx + a * qy
    end

    if S.cfg.clamp_offsheet_markers then
        outX = clamp_num(outX, -985.0, 985.0)
        outY = clamp_num(outY, -985.0, 985.0)
    end
    return outX, outY
end

local function ensure_umg_classes()
    if not valid(S.umg_canvas_cls) then
        pcall(function() S.umg_canvas_cls = StaticFindObject("/Script/UMG.CanvasPanel") end)
    end
    if not valid(S.umg_image_cls) then
        pcall(function() S.umg_image_cls = StaticFindObject("/Script/UMG.Image") end)
    end
    if not valid(S.kismet_render_lib) then
        pcall(function() S.kismet_render_lib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary") end)
    end
    return valid(S.umg_canvas_cls) and valid(S.umg_image_cls) and valid(S.kismet_render_lib)
end

local function pin_texture_against_gc(icon_key, tex)
    if not (valid(S.umg_image_cls) and is_healthy_texture(tex)) then
        S.textures_rooted = false
        return false
    end

    if not valid(S.transient_pkg) then
        pcall(function() S.transient_pkg = StaticFindObject("/Engine/Transient") end)
    end
    local outer = valid(S.transient_pkg) and S.transient_pkg or S.engine_obj
    if not valid(outer) then
        S.textures_rooted = false
        return false
    end

    local pin = S.texture_pins[icon_key]
    local pin_name = "SH2ModIconPin_" .. tostring(icon_key)
    if not valid(pin) then
        pin = nil
        -- Reuse existing RootSet UImage pin if UE4SS hot-reloaded Lua scripts mid-session
        pcall(function()
            pin = StaticFindObject("/Engine/Transient." .. pin_name)
        end)
    end
    if not valid(pin) then
        pin = nil
        -- Construct a uniquely named native RootSet UImage (RF_MarkAsRootSet -> UE5 AddToRoot()) so
        -- UE5's C++ TFastReferenceCollector traverses pin.Brush.ResourceObject (UPROPERTY) on every GC pass!
        pcall(function()
            pin = StaticConstructObject(S.umg_image_cls, outer, FName(pin_name), RF_MARK_ROOTSET)
        end)
        if not valid(pin) then
            pcall(function()
                pin = StaticConstructObject(S.umg_image_cls, outer)
            end)
        end
    end
    if valid(pin) then
        S.texture_pins[icon_key] = pin
    end

    local rooted = false
    if valid(pin) then
        pcall(function()
            pin:SetVisibility(2) -- Collapsed
            pin:SetBrushFromTexture(tex, false)
        end)
        pcall(function()
            rooted = (pin:HasAnyInternalFlags(INT_ROOTSET_FLAG) == true)
        end)
    end

    if not rooted then
        S.textures_rooted = false
    end
    if not S.pin_logged then
        S.pin_logged = true
        log_info("Icon textures GC-pin initialized (RootSet=" .. tostring(rooted) .. ")")
    end
    return rooted
end

local function get_icon_texture(world_ctx, icon_key)
    local existing = S.textures[icon_key]
    if is_healthy_texture(existing) then
        local pin = S.texture_pins[icon_key]
        if valid(pin) then
            pcall(function() pin:SetBrushFromTexture(existing, false) end)
        end
        return existing
    end
    S.textures[icon_key] = nil

    local path = ICON_FILES[icon_key]
    if not (path and valid(S.kismet_render_lib) and valid(world_ctx)) then
        return nil
    end
    local tex = nil
    local ok, err = pcall(function()
        tex = S.kismet_render_lib:ImportFileAsTexture2D(world_ctx, path)
    end)
    if ok and is_healthy_texture(tex) then
        S.textures[icon_key] = tex
        pin_texture_against_gc(icon_key, tex)
        log_debug("Imported PNG texture [" .. icon_key .. "] -> " .. path)
        return tex
    else
        log_error("Failed to import PNG [" .. tostring(icon_key) .. "] from " .. tostring(path) .. ": " .. tostring(err))
        return nil
    end
end

local function apply_entry_visual_state(cur, tree, canvas, anc, entry)
    local m = entry.data
    local img = entry.img
    if not valid(img) then return end

    local enabled = is_layer_enabled(m)
    local collected = enabled and is_marker_collected(m) or false
    local show_collected_mode = (S.cfg.collected_mode == "show_collected")

    if (not enabled) or (collected and not show_collected_mode) then
        pcall(function() img:SetVisibility(2) end) -- ESlateVisibility::Collapsed
        if valid(entry.overlay) then
            pcall(function() entry.overlay:SetVisibility(2) end)
        end
        return
    end

    local sz = S.cfg.marker_size
    if entry.applied_size ~= sz then
        pcall(function()
            if valid(img.Slot) then
                img.Slot:SetSize({ X = sz, Y = sz })
                entry.applied_size = sz
            end
        end)
    end

    local tex = get_icon_texture(cur, m.icon or m.cat)
    if not is_healthy_texture(tex) and m.icon then
        tex = get_icon_texture(cur, m.cat) -- fallback to category icon (icon_ending.png)
    end
    if not is_healthy_texture(tex) then
        pcall(function() img:SetVisibility(2) end)
        return
    end
    local t_addr = get_addr(tex)
    if t_addr ~= 0 and entry.tex_addr ~= t_addr then
        pcall(function()
            img:SetBrushFromTexture(tex, false)
            entry.tex_addr = t_addr
        end)
    end

    local col = get_category_color(m.cat, m.icon)
    local alpha = col.A
    if collected and show_collected_mode then
        alpha = clamp_num(col.A * S.cfg.collected_opacity_scale, 0.05, 1.0)
    end
    pcall(function()
        img:SetColorAndOpacity({ R = col.R, G = col.G, B = col.B, A = alpha })
        img:SetVisibility(0) -- ESlateVisibility::Visible
    end)

    -- Handle show_collected X cross-out overlay
    if collected and show_collected_mode then
        local ov = entry.overlay
        if not valid(ov) and valid(tree) and valid(canvas) then
            pcall(function()
                ov = StaticConstructObject(S.umg_image_cls, tree)
                if valid(ov) then
                    local oslot = canvas:AddChildToCanvas(ov)
                    if valid(oslot) then
                        oslot:SetAnchors(anc)
                        oslot:SetAlignment({ X = 0.5, Y = 0.5 })
                        oslot:SetPosition({ X = entry.px, Y = entry.py })
                        oslot:SetSize({ X = sz, Y = sz })
                        oslot:SetZOrder((CATEGORY_ZORDER[m.cat] or 10) + 1)
                        entry.overlay = ov
                        entry.ov_size = sz
                        entry.ov_tex_addr = 0
                    end
                end
            end)
        end
        if valid(ov) then
            if entry.ov_size ~= sz then
                pcall(function()
                    if valid(ov.Slot) then
                        ov.Slot:SetSize({ X = sz, Y = sz })
                        entry.ov_size = sz
                    end
                end)
            end
            local otex = get_icon_texture(cur, "collected_overlay")
            if is_healthy_texture(otex) then
                local ot_addr = get_addr(otex)
                if ot_addr ~= 0 and entry.ov_tex_addr ~= ot_addr then
                    pcall(function()
                        ov:SetBrushFromTexture(otex, false)
                        entry.ov_tex_addr = ot_addr
                    end)
                end
                local ocol = S.cfg.color_collected_overlay
                pcall(function()
                    ov:SetColorAndOpacity({ R = ocol.R, G = ocol.G, B = ocol.B, A = ocol.A })
                    ov:SetVisibility(0)
                end)
            else
                pcall(function() ov:SetVisibility(2) end)
            end
        end
    elseif valid(entry.overlay) then
        pcall(function() entry.overlay:SetVisibility(2) end)
    end
end

local function emit_status(sheet_data, st, tag)
    if not S.cfg.debug_logging then return end
    local enabled_n, collected_n, visible_n = 0, 0, 0
    local show_collected_mode = (S.cfg.collected_mode == "show_collected")
    for i = 1, #st.entries do
        local m = st.entries[i].data
        if is_layer_enabled(m) then
            enabled_n = enabled_n + 1
            local c = is_marker_collected(m)
            if c then collected_n = collected_n + 1 end
            if (not c) or show_collected_mode then visible_n = visible_n + 1 end
        end
    end
    local tex_n = 0
    for _, t in pairs(S.textures) do
        if valid(t) then tex_n = tex_n + 1 end
    end
    local row_n = 0
    for _ in pairs(S.collected_rows) do row_n = row_n + 1 end
    local fx, fy = 0, 0
    if st.entries[1] then fx, fy = st.entries[1].px, st.entries[1].py end
    print(string.format("%s [STATUS:%s] widget=%s enum=%s db=%d layer_enabled=%d collected=%d visible=%d textures=%d injected=%d hidden=%s ng=%s collected_rows=%d first=(%.0f,%.0f)\n",
        MOD_TAG, tostring(tag), tostring(sheet_data.widget_class), tostring(sheet_data.map_enum),
        #sheet_data.markers, enabled_n, collected_n, visible_n, tex_n, #st.entries,
        tostring(S.markers_hidden), tostring(S.is_ng_plus), row_n, fx, fy))
end

local function build_or_update_sheet(mr, cur, sheet_data)
    if not ensure_umg_classes() then
        note_once("umg_classes", "UMG/KismetRenderingLibrary classes not resolved (canvas/image/lib)")
        return false
    end

    local addr = get_addr(cur)
    if addr == 0 then return false end

    local tree = nil
    pcall(function() tree = cur.WidgetTree end)
    if not valid(tree) then
        note_once("tree" .. addr, "CurrentMapWidget.WidgetTree invalid for " .. tostring(sheet_data.widget_class))
        return false
    end

    local cal = read_sheet_calibration(cur)
    if not cal then
        note_once("cal" .. addr, "read_sheet_calibration FAILED (Anchor1/Anchor2 slot or host invalid) for " .. tostring(sheet_data.widget_class))
        return false
    end

    local st = S.sheets[addr]
    local dirty = false

    if not (st and valid(st.canvas) and st.widget_class == sheet_data.widget_class) then
        -- Construct dedicated SH2ModMarkersCanvas overlay inside CanvasPanel_0 (ZOrder = 100)
        local canvas = nil
        pcall(function() canvas = StaticConstructObject(S.umg_canvas_cls, tree) end)
        if not valid(canvas) then return false end

        local cslot = nil
        pcall(function() cslot = cal.host:AddChildToCanvas(canvas) end)
        if not valid(cslot) then return false end

        pcall(function()
            cslot:SetAnchors({ Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 1.0, Y = 1.0 } })
            cslot:SetOffsets({ Left = 0.0, Top = 0.0, Right = 0.0, Bottom = 0.0 })
            cslot:SetZOrder(100)
            canvas:SetVisibility(S.markers_hidden and 2 or 4) -- 2=Collapsed, 4=SelfHitTestInvisible
        end)

        -- Also attach hidden 0x0 per-sheet texture anchor UImages onto this live WidgetTree
        -- so UWorld -> MapRenderer -> CurrentMapWidget -> WidgetTree keeps all 6 UTexture2Ds
        -- referenced via UImage.Brush.ResourceObject even if RootSet pinning is unavailable!
        local sheet_tex_anchors = {}
        for icon_key, _ in pairs(ICON_FILES) do
            local t = get_icon_texture(cur, icon_key)
            if is_healthy_texture(t) then
                pcall(function()
                    local aimg = StaticConstructObject(S.umg_image_cls, tree)
                    if valid(aimg) then
                        local aslot = canvas:AddChildToCanvas(aimg)
                        if valid(aslot) then
                            aslot:SetSize({ X = 0.0, Y = 0.0 })
                        end
                        aimg:SetBrushFromTexture(t, false)
                        aimg:SetVisibility(2) -- Collapsed
                        sheet_tex_anchors[#sheet_tex_anchors + 1] = aimg
                    end
                end)
            end
        end

        local entries = {}
        local sz = S.cfg.marker_size
        for i = 1, #sheet_data.markers do
            local m = sheet_data.markers[i]
            local px, py = project_world_to_canvas(m.x, m.y, cal)
            local img = nil
            pcall(function() img = StaticConstructObject(S.umg_image_cls, tree) end)
            if valid(img) then
                local islot = nil
                pcall(function() islot = canvas:AddChildToCanvas(img) end)
                if valid(islot) then
                    pcall(function()
                        islot:SetAnchors(cal.anchors)
                        islot:SetAlignment({ X = 0.5, Y = 0.5 })
                        islot:SetPosition({ X = px, Y = py })
                        islot:SetSize({ X = sz, Y = sz })
                        islot:SetZOrder(CATEGORY_ZORDER[m.cat] or 10)
                    end)

                    local entry = {
                        data = m,
                        img = img,
                        overlay = nil,
                        px = px,
                        py = py,
                        applied_size = sz,
                        tex_addr = 0,
                        ov_tex_addr = 0,
                        ov_size = 0,
                    }
                    apply_entry_visual_state(cur, tree, canvas, cal.anchors, entry)
                    entries[#entries + 1] = entry
                end
            end
        end

        st = {
            canvas = canvas,
            tex_anchors = sheet_tex_anchors,
            widget_class = sheet_data.widget_class,
            anchors = cal.anchors,
            entries = entries,
            applied_rev = S.state_rev,
            applied_cfg_rev = S.config_rev,
            applied_hidden = S.markers_hidden,
        }
        S.sheets[addr] = st
        dirty = true
        log_debug(string.format("Injected %d markers onto %s (enum=%s, rot=%.1f)",
            #entries, tostring(sheet_data.widget_class), tostring(sheet_data.map_enum), cal.rot))
    else
        -- Existing sheet: update ONLY if state_rev, config_rev, or markers_hidden changed!
        if st.applied_hidden ~= S.markers_hidden then
            pcall(function() st.canvas:SetVisibility(S.markers_hidden and 2 or 4) end)
            st.applied_hidden = S.markers_hidden
            dirty = true
        end
        if st.applied_cfg_rev ~= S.config_rev then
            for i = 1, #st.entries do
                local e = st.entries[i]
                local px, py = project_world_to_canvas(e.data.x, e.data.y, cal)
                if e.px ~= px or e.py ~= py then
                    e.px, e.py = px, py
                    if valid(e.img) then
                        pcall(function()
                            if valid(e.img.Slot) then e.img.Slot:SetPosition({ X = px, Y = py }) end
                        end)
                    end
                    if valid(e.overlay) then
                        pcall(function()
                            if valid(e.overlay.Slot) then e.overlay.Slot:SetPosition({ X = px, Y = py }) end
                        end)
                    end
                end
            end
            st.applied_cfg_rev = S.config_rev
            dirty = true
        end
        if st.applied_rev ~= S.state_rev then
            for i = 1, #st.entries do
                apply_entry_visual_state(cur, tree, st.canvas, st.anchors, st.entries[i])
            end
            st.applied_rev = S.state_rev
            dirty = true
        end
    end

    -- Trigger layout prepass + RenderTarget redraw ONLY when dirty!
    if dirty then
        pcall(function() st.canvas:InvalidateLayoutAndVolatility() end)
        pcall(function() cur:ForceLayoutPrepass() end)
        if valid(mr) and valid(mr.Widget) then
            pcall(function() mr.Widget:RequestRedraw() end)
        end
    end
    if dirty or S.force_status then
        emit_status(sheet_data, st, dirty and "update" or "f8")
    end
    return dirty
end

-- ----------------------------------------------------------------------------
-- 8. Main Game-Thread Poll Tick & Hotkey Actions
-- ----------------------------------------------------------------------------
local register_configured_hotkeys -- forward declaration

local function process_pending_hotkey_actions()
    if S.pending_reload then
        S.pending_reload = false
        local ok = load_config_file()
        register_configured_hotkeys()
        S.uca_blob_checked_addr = 0
        S.uca_blob_sig = "" -- force GlimpsesOfPast re-evaluation on F8 reload
        S.last_state_fingerprint = "" -- force state re-evaluation
        S.config_rev = S.config_rev + 1
        S.state_rev = S.state_rev + 1
        S.notes = {}
        S.force_status = true
        log_info(string.format("Reloaded config.ini (%s) | mode=%s size=%.0f memos=%s photos=%s glimpses=%s ending=%s keys=%s",
            ok and "OK" or "defaults",
            S.cfg.collected_mode, S.cfg.marker_size,
            tostring(S.cfg.show_memos), tostring(S.cfg.show_strange_photos),
            tostring(S.cfg.show_glimpses), tostring(S.cfg.show_ending_items),
            tostring(S.cfg.show_key_items)))
    end

    if S.pending_toggle then
        S.pending_toggle = false
        S.markers_hidden = not S.markers_hidden
        log_info("Map markers " .. (S.markers_hidden and "HIDDEN" or "SHOWN") .. " (" .. S.cfg.toggle_markers_key .. ")")
    end
end

local BOOT_GRACE_TICKS = 25 -- ~5.0 s boot grace window (avoids UE4SS FName unhook & initial engine boot)
local async_boot_ticks = 0

local function on_game_thread_tick()
    S.tick_counter = S.tick_counter + 1
    if S.tick_counter == 1 then
        log_debug("first tick executed on game thread (scheduler=" .. tostring(S.scheduler_name or "unknown") .. ")")
    elseif S.tick_counter == 5 then
        note_once("heartbeat", "scheduler heartbeat: tick #5 ok (loop continues cleanly)")
    end
    process_pending_hotkey_actions()

    -- Transition & Loading-Screen Safety Guard: verify active gameplay BEFORE touching UMG / MapRenderer!
    local world, player, items = get_active_gameplay_context()
    if not player then
        if next(S.sheets) ~= nil or S.was_map_open then
            release_transient_map_objects()
        end
        S.was_map_open = false
        return
    end

    -- Check all live MapRenderer_BP_C instances
    local mrs = nil
    pcall(function() mrs = FindAllOf("MapRenderer_BP_C") end)
    note_once("maps", "map renderers open: " .. tostring(mrs and #mrs or 0))
    if not mrs or #mrs == 0 then
        if S.was_map_open then
            S.was_map_open = false
            release_transient_map_objects()
        end
        -- Lightweight ~2.0 s background check for save-slot continuity & live streamed Glimpses while map is closed
        if (S.tick_counter % 10) == 0 then
            check_session_continuity(world, player, items)
            scan_live_glimpses_and_focusables()
        end
        return
    end

    -- Collect all valid, non-destroying (mr, cur, sheet_data) pairs across active MapRenderer_BP_C instances
    local active_pairs = {}
    local active_addrs = {}
    local active_sheet_datas = {}

    for i = 1, #mrs do
        local mr = mrs[i]
        if valid(mr) then
            local mr_destroying = false
            pcall(function() mr_destroying = (mr.bActorIsBeingDestroyed == true) end)
            if not mr_destroying and valid(mr.Widget) then
                local rw = nil
                pcall(function() rw = mr.Widget:GetUserWidgetObject() end)
                if valid(rw) then
                    local cur = nil
                    pcall(function() cur = rw.CurrentMapWidget end)
                    if valid(cur) then
                        local wcls = get_class_short_name(cur)
                        local sdata = wcls and Data.by_widget[wcls] or nil
                        if not sdata then
                            note_once("noclass", "CurrentMapWidget class lookup FAILED: got '" .. tostring(wcls) .. "' full=" .. full_name(cur) .. " (not in Data.by_widget)")
                        end
                        if sdata then
                            sdata.widget_class = wcls
                            local addr = get_addr(cur)
                            if addr ~= 0 then
                                active_addrs[addr] = true
                                active_pairs[#active_pairs + 1] = { mr = mr, cur = cur, sdata = sdata }
                                if #sdata.markers > 0 then
                                    active_sheet_datas[#active_sheet_datas + 1] = sdata
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    -- Prune stale/closed floor widget entries automatically
    for addr in pairs(S.sheets) do
        if not active_addrs[addr] then
            S.sheets[addr] = nil
        end
    end

    if #active_pairs == 0 then
        if S.was_map_open then
            S.was_map_open = false
            release_transient_map_objects()
        end
        return
    end

    -- Sync per-save collected state immediately on map open, on reload, or every ~600 ms while open
    local just_opened = not S.was_map_open
    S.was_map_open = true
    if just_opened then
        -- Clear negative saved-actor lookup cache on fresh map open so newly saved actors re-check once
        for k, v in pairs(S.saved_guid_cache) do
            if v == false then S.saved_guid_cache[k] = nil end
        end
    end
    if just_opened or S.last_state_fingerprint == "" or (S.tick_counter % 3) == 0 then
        sync_per_save_state(world, player, items, active_sheet_datas)
    end

    -- Populate newly spawned sheets (including 3D floor-flip renderers) & refresh dirty sheets
    for i = 1, #active_pairs do
        local p = active_pairs[i]
        if #p.sdata.markers > 0 then
            build_or_update_sheet(p.mr, p.cur, p.sdata)
        else
            note_once("empty" .. tostring(p.sdata.widget_class), "sheet " .. tostring(p.sdata.widget_class) .. " matched but has 0 DB markers")
        end
    end
    S.force_status = false
end

local function trigger_immediate_tick()
    if async_boot_ticks <= BOOT_GRACE_TICKS or S.busy then return end
    S.busy = true
    ExecuteInGameThread(function()
        local ok, err = pcall(on_game_thread_tick)
        if not ok then
            log_error("Tick error: " .. tostring(err))
        end
        S.busy = false
    end)
end

register_configured_hotkeys = function()
    if type(Key) ~= "table" or type(RegisterKeyBind) ~= "function" then return end

    local function ensure_key_bound(key_name)
        if not key_name or FORBIDDEN_KEYS[key_name] or S.bound_keys[key_name] then
            return
        end
        local key_code = Key[key_name]
        if not key_code then
            log_error("Unknown UE4SS Key." .. tostring(key_name) .. " in config.ini")
            return
        end
        local ok, err = pcall(function()
            RegisterKeyBind(key_code, function()
                if S.cfg.toggle_markers_key == key_name then
                    S.pending_toggle = true
                    trigger_immediate_tick()
                elseif S.cfg.reload_config_key == key_name then
                    S.pending_reload = true
                    trigger_immediate_tick()
                end
            end)
        end)
        if ok then
            S.bound_keys[key_name] = true
            log_debug("Registered hotkey Key." .. key_name)
        else
            log_error("Failed to bind Key." .. tostring(key_name) .. ": " .. tostring(err))
        end
    end

    ensure_key_bound(S.cfg.toggle_markers_key)
    ensure_key_bound(S.cfg.reload_config_key)
end

-- ----------------------------------------------------------------------------
-- 9. Mod Initialization (Zero Load-Time Hooks)
-- ----------------------------------------------------------------------------
load_config_file()
register_configured_hotkeys()

-- Use the proven crash-free LoopAsync(200) + ExecuteInGameThread scheduler with a 5.0 s startup
-- boot grace window (eliminating both recursive ExecuteInGameThreadWithDelay vector mutation and
-- early-boot GameThread contention during UE4SS's FName constructor unhook window).
S.scheduler_name = "LoopAsync+ExecuteInGameThread"
local busy_watchdog = 0
LoopAsync(200, function()
    async_boot_ticks = async_boot_ticks + 1
    if async_boot_ticks <= BOOT_GRACE_TICKS then
        return false -- wait for UE5 + UE4SS boot & FName unhook to settle
    end
    if S.busy then
        busy_watchdog = busy_watchdog + 1
        if busy_watchdog > 20 then
            S.busy = false
            busy_watchdog = 0
        end
    else
        busy_watchdog = 0
        S.busy = true
        ExecuteInGameThread(function()
            local ok, err = pcall(on_game_thread_tick)
            if not ok then
                log_error("Async tick error: " .. tostring(err))
            end
            S.busy = false
        end)
    end
    return false -- keep LoopAsync running
end)

log_info(string.format(
    "v1.0.7 initialized | %d markers across %d sheets | Toggle=%s Reload=%s Mode=%s",
    (Data.stats and Data.stats.total_unique_markers) or 0,
    41,
    S.cfg.toggle_markers_key,
    S.cfg.reload_config_key,
    S.cfg.collected_mode
))
log_debug(string.format("paths: raw_source='%s' root='%s' assets='%s'", tostring(RAW_SOURCE), tostring(MOD_ROOT), tostring(ASSETS_DIR)))
for name, p in pairs(ICON_FILES) do
    if not file_exists(p) then
        log_error("icon missing on disk: " .. name .. " -> " .. p)
    end
end
