-- Adobe ADEPT activation management for BorrowBox.
--
-- The activation is an anonymous Adobe device activation (no Adobe ID),
-- created on the first download and stored in the BorrowBox data directory
-- via borrowbox.storage. Adobe ties each loan to the activation that first
-- downloaded it, so the activation can be backed up to and restored from a
-- file. It is only needed to download/decrypt books, not to read them.

local adobe = require("borrowbox.adobe.adobe")
local storage = require("borrowbox.storage")
local lfs = require("libs/libkoreader-lfs")

local Activation = {}

-- Returns the restored activation table, or nil and a reason.
function Activation.load()
    return storage.loadActivation()
end

function Activation.exists()
    local attr = lfs.attributes(storage.getActivationPath())
    return attr ~= nil and attr.mode == "file"
end

-- Create a new anonymous Adobe activation and save it. Requires network.
function Activation.create()
    local auth_info, auth_err = adobe.getAuthenticationServiceInfo()
    if not auth_info then return nil, auth_err end

    local creds, sign_in_err = adobe.signIn("anonymous", "", "", auth_info.certificate)
    if not creds then return nil, sign_in_err end

    local device_uuid, fingerprint_or_err = adobe.activate(creds.user, creds.deviceKey, creds.pkcs12)
    if not device_uuid then return nil, fingerprint_or_err end

    local activation = {
        creds = creds,
        deviceUUID = device_uuid,
        fingerprint = fingerprint_or_err,
        authCert = auth_info.certificate,
    }
    local saved, save_err = storage.saveActivation(nil, activation)
    if not saved then return nil, save_err end
    return activation
end

-- Copy the saved activation to `directory`. Returns the backup file path.
function Activation.backup(directory)
    if not Activation.exists() then
        return nil, "There is no activation to back up yet"
    end
    -- Validate before copying so a backup is always restorable.
    local ok, err = storage.loadActivation()
    if not ok then return nil, err end

    local file = io.open(storage.getActivationPath(), "rb")
    if not file then return nil, "Could not read the activation" end
    local contents = file:read("*a")
    file:close()

    local name = "borrowbox-adobe-activation-" .. os.date("%Y%m%d-%H%M%S") .. ".json"
    local path = (directory:gsub("/+$", "")) .. "/" .. name
    local written, write_err = storage.writeFile(path, contents)
    if not written then return nil, write_err end
    return path
end

-- Validate a backup file and make it the active activation.
function Activation.restore(path)
    local activation, err = storage.loadActivation(path)
    if not activation then
        return nil, err or "Not a valid BorrowBox activation backup"
    end
    local saved, save_err = storage.saveActivation(nil, activation)
    if not saved then return nil, save_err end
    return true
end

return Activation
