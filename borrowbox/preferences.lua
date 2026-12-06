local ffi = require("ffi")
local ffiUtil = require("ffi/util")
local DataStorage = require("datastorage")
local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local storage = require("borrowbox.storage")
local _ = require("gettext")

require("ffi/posix_h")

local preferences = { MAX_SIZE = 65536 }
local FORMAT = "borrowbox-preferences"
local VERSION = 1

local function isDirectory(path)
    return type(path) == "string" and path ~= "" and lfs.attributes(path, "mode") == "directory"
end

-- Default folder for books and ACSM files: KOReader's Home folder, then the
-- device's default home, then the last browsed folder. Always absolute.
local function lastUsedDirectory()
    local settings = rawget(_G, "G_reader_settings")
    local candidates = {}
    if settings and settings.readSetting then
        candidates[#candidates + 1] = settings:readSetting("home_dir")
    end
    local ok, Device = pcall(require, "device")
    if ok and type(Device) == "table" then
        candidates[#candidates + 1] = Device.home_dir
    end
    if settings and settings.readSetting then
        candidates[#candidates + 1] = settings:readSetting("lastdir")
    end
    for _i, path in ipairs(candidates) do
        if isDirectory(path) then
            return ffiUtil.realpath(path) or path
        end
    end
    local data_dir = DataStorage:getDataDir()
    return ffiUtil.realpath(data_dir) or data_dir
end

function preferences.getPath()
    return storage.getDataDirectory() .. "/preferences.json"
end

function preferences.getDefaults()
    local directory = lastUsedDirectory()
    return {
        library_url = "",
        username = "",
        download_dir = directory,
        books_dir = directory,
        open_after_download = false,
        delete_acsm = true,
        manage_loans = false,
    }
end

local function normalize(values)
    if type(values) ~= "table" then
        return nil, _("Invalid BorrowBox preferences")
    end
    local defaults = preferences.getDefaults()
    local clean = {}
    local username = values.username
    if username == nil then
        username = defaults.username
    end
    if type(username) ~= "string" or #username > 1024 or
        username:find("%z") then
        return nil, _("Invalid BorrowBox username")
    end
    clean.username = username
    local library_url = values.library_url
    if library_url == nil then
        library_url = defaults.library_url
    end
    if type(library_url) ~= "string" or #library_url > 2048 or
        library_url:find("%s") or library_url:find("%z") then
        return nil, _("Invalid BorrowBox library URL")
    end
    if library_url ~= "" then
        local socket_url = require("socket.url")
        local parsed = socket_url.parse(library_url)
        if not parsed or parsed.scheme ~= "https" or not parsed.host or
            parsed.path and parsed.path ~= "/" or parsed.query or parsed.fragment then
            return nil, _("Library URL must be an HTTPS base address")
        end
        clean.library_url = library_url:gsub("/+$", "")
    else
        clean.library_url = ""
    end
    for _i, key in ipairs({ "download_dir", "books_dir" }) do
        local value = values[key]
        if value == nil then
            value = defaults[key]
        end
        if type(value) ~= "string" or value == "" or value:find("%z") then
            return nil, _("Invalid BorrowBox directory setting")
        end
        clean[key] = value
    end
    -- "Manage loan periods" was called "Delete books when the loan ends"
    -- (delete_expired) before renew and return were added; keep its value.
    if values.manage_loans == nil and type(values.delete_expired) == "boolean" then
        values = setmetatable({ manage_loans = values.delete_expired }, { __index = values })
    end
    for _i, key in ipairs({ "open_after_download", "delete_acsm", "manage_loans" }) do
        local value = values[key]
        if value == nil then
            value = defaults[key]
        end
        if type(value) ~= "boolean" then
            return nil, _("Invalid BorrowBox behaviour setting")
        end
        clean[key] = value
    end
    return clean
end

local function decodeContents(contents)
    if type(contents) ~= "string" or #contents > preferences.MAX_SIZE then
        return nil, _("Preferences file is too large or unreadable")
    end
    local ok, envelope = pcall(json.decode, contents)
    if not ok or type(envelope) ~= "table" then
        return nil, _("Preferences file contains invalid JSON")
    end
    if envelope.format ~= FORMAT or envelope.version ~= VERSION then
        return nil, _("Unsupported BorrowBox preferences format")
    end
    return normalize(envelope.preferences)
end

local function readFile(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then
        return nil
    end
    if attr.mode ~= "file" or attr.size > preferences.MAX_SIZE then
        return nil, _("Preferences path is not a valid regular file")
    end
    local file = io.open(path, "rb")
    if not file then
        return nil, _("Could not open BorrowBox preferences")
    end
    local contents = file:read(preferences.MAX_SIZE + 1)
    local closed = file:close()
    if not contents or not closed or #contents > preferences.MAX_SIZE then
        return nil, _("Could not read BorrowBox preferences")
    end
    return contents
end

local function decodeFile(path)
    local contents, read_error = readFile(path)
    if not contents then
        return nil, read_error
    end
    return decodeContents(contents)
end

function preferences.load(path)
    path = path or preferences.getPath()
    local current, current_error = decodeFile(path)
    if current then
        return current
    end
    local backup, backup_error = decodeFile(path .. ".old")
    if backup then
        logger.warn("[BorrowBox preferences] recovered settings from backup")
        return backup
    end
    if current_error then
        logger.warn("[BorrowBox preferences] main settings file could not be loaded:", current_error)
    end
    if backup_error then
        logger.warn("[BorrowBox preferences] backup settings file could not be loaded:", backup_error)
    end
    return preferences.getDefaults()
end

function preferences.save(values, path)
    local use_default_path = path == nil
    path = path or preferences.getPath()
    if use_default_path then
        local directory_ok, directory_error = storage.ensureDataDirectory()
        if not directory_ok then return nil, directory_error end
    end
    local clean, validation_error = normalize(values)
    if not clean then
        return nil, validation_error
    end
    local ok, encoded = pcall(json.encode, {
        format = FORMAT,
        version = VERSION,
        preferences = clean,
    })
    if not ok or type(encoded) ~= "string" or #encoded + 1 > preferences.MAX_SIZE then
        return nil, _("Could not encode BorrowBox preferences")
    end
    local existing, read_error = readFile(path)
    if read_error then
        return nil, read_error
    end
    if existing then
        local valid = decodeContents(existing)
        if valid then
            local backup_ok = storage.writeFile(path .. ".old", existing)
            if not backup_ok then
                return nil, _("Could not create BorrowBox preferences backup")
            end
        end
    end
    local saved, save_error = storage.writeFile(path, encoded .. "\n")
    if not saved then
        return nil, save_error or _("Could not save BorrowBox preferences")
    end
    return true
end

function preferences.validateDirectory(path)
    if type(path) ~= "string" or path == "" or path:find("%z") then
        return nil, _("Please choose a valid directory")
    end
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "directory" then
        return nil, _("The selected directory does not exist")
    end
    if ffi.C.access(path, ffi.C.W_OK + ffi.C.X_OK) ~= 0 then
        return nil, _("The selected directory is not writable")
    end
    return true
end

function preferences.getDirectoryStartPath(kind, values)
    values = values or preferences.load()
    local key = kind == "books" and "books_dir" or "download_dir"
    local path = values[key]
    local attr = type(path) == "string" and lfs.attributes(path) or nil
    if attr and attr.mode == "directory" then
        return path
    end
    return lastUsedDirectory()
end

return preferences
