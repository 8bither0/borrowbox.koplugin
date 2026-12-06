local adobe = require("borrowbox.adobe.adobe")
local crypto = require("borrowbox.adobe.util.crypto")
local ffi = require("ffi")
local ffiUtil = require("ffi/util")
local DataStorage = require("datastorage")
local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")
local T = ffiUtil.template
local util = require("util")

require("ffi/posix_h")

local storage = { MAX_SIZE = 1024 * 1024 }
local required = { "deviceKey", "privateLicenseKey", "user", "pkcs12", "deviceUUID", "fingerprint" }
local optional = { "username", "licenseCert", "authCert", "activationURL" }

function storage.getDataDirectory()
    return DataStorage:getSettingsDir() .. "/borrowbox"
end

function storage.getActivationPath()
    return storage.getDataDirectory() .. "/activation.json"
end

function storage.ensureDataDirectory()
    local settings_dir = DataStorage:getSettingsDir()
    local parent = lfs.symlinkattributes(settings_dir)
    if not parent or parent.mode ~= "directory" then
        return nil, _("BorrowBox settings parent is not a real directory")
    end
    local path = storage.getDataDirectory()
    local attr = lfs.symlinkattributes(path)
    if attr then
        if attr.mode ~= "directory" then
            return nil, _("BorrowBox data path is not a real directory")
        end
        return true
    end
    local made, make_error = util.makePath(path)
    if not made then
        return nil, make_error or _("Could not create BorrowBox data directory")
    end
    attr = lfs.symlinkattributes(path)
    if not attr or attr.mode ~= "directory" then
        return nil, _("BorrowBox data directory could not be verified")
    end
    return true
end

function storage.deleteDataDirectory()
    local settings_dir = DataStorage:getSettingsDir()
    local path = storage.getDataDirectory()
    if path ~= settings_dir .. "/borrowbox" then
        return nil, _("Refusing to delete an unexpected BorrowBox data path")
    end
    local parent = lfs.symlinkattributes(settings_dir)
    if not parent or parent.mode ~= "directory" then
        return nil, _("BorrowBox settings parent is not a real directory")
    end
    local root = lfs.symlinkattributes(path)
    if not root then return true end
    if root.mode ~= "directory" then
        return nil, _("BorrowBox data path is not a real directory")
    end
    local function remove_tree(directory)
        local attr = lfs.symlinkattributes(directory)
        if not attr then return true end
        if attr.mode ~= "directory" then
            local removed, remove_error = os.remove(directory)
            return removed ~= nil, remove_error
        end
        local called, iterator, state = pcall(lfs.dir, directory)
        if not called then return nil, iterator end
        for entry in iterator, state do
            if entry ~= "." and entry ~= ".." then
                local ok, remove_error = remove_tree(directory .. "/" .. entry)
                if not ok then return nil, remove_error end
            end
        end
        local removed, remove_error = lfs.rmdir(directory)
        return removed == true, remove_error
    end
    local called, removed, remove_error = pcall(remove_tree, path)
    if not called then return nil, removed end
    if not removed then return nil, remove_error or _("Could not remove BorrowBox data directory") end
    return true
end

local function validate(blob)
    if type(blob) ~= "table" then
        return nil, _("Missing activation data")
    end
    local clean = {}
    for _i, key in ipairs(required) do
        if type(blob[key]) ~= "string" or blob[key] == "" then
            return nil, T(_("Missing or invalid activation field: %1"), key)
        end
        clean[key] = blob[key]
    end
    for _i, key in ipairs(optional) do
        if blob[key] ~= nil and type(blob[key]) ~= "string" then
            return nil, T(_("Invalid activation field: %1"), key)
        end
        clean[key] = blob[key]
    end
    local ok, restored = pcall(adobe.restoreActivation, clean)
    if not ok or not restored then
        return nil, _("Activation keys could not be restored")
    end
    local decoded, key = pcall(crypto.decodepkcs12, clean.pkcs12, restored.creds.deviceKey)
    if not decoded or not key then
        return nil, _("Activation authentication key could not be restored")
    end
    return clean
end

function storage.writeFile(path, contents)
    if type(contents) ~= "string" or #contents + 1 > storage.MAX_SIZE then
        return nil, _("Invalid or oversized BorrowBox data")
    end
    local attr = lfs.symlinkattributes(path)
    if attr and attr.mode ~= "file" then
        return nil, _("BorrowBox data destination is not a regular file")
    end
    local template = path .. ".tmp.XXXXXX"
    local buffer = ffi.new("char[?]", #template + 1, template)
    local fd = ffi.C.mkstemps(buffer, 0)
    if fd < 0 then
        return nil, _("Could not create a temporary BorrowBox file")
    end
    local temp = ffi.string(buffer)
    local ok = ffiUtil.writeToFD(fd, contents) and ffiUtil.fsyncOpenedFile(fd, true)
    local closed = ffi.C.close(fd) == 0
    if not ok or not closed or not os.rename(temp, path) then
        os.remove(temp)
        return nil, _("Could not save BorrowBox data")
    end
    local synced, sync_error = ffiUtil.fsyncDirectory(path)
    if not synced then
        logger.warn("[BorrowBox storage] directory sync failed after save:", sync_error)
    end
    return true
end

function storage.saveActivation(path, activation)
    local use_default_path = path == nil
    if use_default_path then
        local directory_ok, directory_error = storage.ensureDataDirectory()
        if not directory_ok then return nil, directory_error end
    end
    if type(activation) ~= "table" or type(activation.creds) ~= "table" then
        return nil, _("Missing Adobe activation")
    end
    local serialized, serialize_error = adobe.serializeActivation(
        activation.creds, activation.deviceUUID, activation.fingerprint,
        activation.authCert, activation.creds.activationURL
    )
    if not serialized then
        return nil, serialize_error or _("Could not serialize Adobe activation")
    end
    local clean, validation_error = validate(serialized)
    if not clean then
        return nil, validation_error
    end
    local ok, encoded = pcall(json.encode, {
        format = "borrowbox-activation",
        version = 1,
        activation = clean,
    })
    if not ok or type(encoded) ~= "string" then
        return nil, _("Could not encode Adobe activation")
    end
    return storage.writeFile(path or storage.getActivationPath(), encoded .. "\n")
end

function storage.loadActivation(path)
    path = path or storage.getActivationPath()
    local attr = lfs.symlinkattributes(path)
    if not attr or attr.mode ~= "file" or attr.size > storage.MAX_SIZE then
        return nil, _("No valid saved Adobe activation was found")
    end
    local file = io.open(path, "rb")
    if not file then
        return nil, _("Could not open saved Adobe activation")
    end
    local contents = file:read(storage.MAX_SIZE + 1)
    local closed = file:close()
    if not contents or not closed or #contents > storage.MAX_SIZE then
        return nil, _("Could not read saved Adobe activation")
    end
    local ok, envelope = pcall(json.decode, contents)
    if not ok or type(envelope) ~= "table" then
        return nil, _("Saved Adobe activation is not valid JSON")
    end
    if envelope.format ~= "borrowbox-activation" or envelope.version ~= 1 then
        return nil, _("Unsupported saved Adobe activation format")
    end
    local clean, validation_error = validate(envelope.activation)
    if not clean then
        return nil, validation_error
    end
    local restored, activation = pcall(adobe.restoreActivation, clean)
    if not restored or not activation then
        return nil, _("Could not restore saved Adobe activation")
    end
    return activation
end

return storage
