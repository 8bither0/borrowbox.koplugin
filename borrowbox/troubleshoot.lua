-- Troubleshooting checks for Advanced > Troubleshooting.
--
-- No UI here. Results are short, non-sensitive lines that are shown to the
-- user and written to KOReader's crash.log. Never include card numbers,
-- PINs, cookies, tokens or Adobe activation details.

local lfs = require("libs/libkoreader-lfs")

local Troubleshoot = {}

local MODULES = {
    "borrowbox.storage", "borrowbox.preferences", "borrowbox.settings",
    "borrowbox.client", "borrowbox.auth", "borrowbox.loans", "borrowbox.session",
    "borrowbox.activation", "borrowbox.downloads", "borrowbox.covers",
    "borrowbox.loandetails", "borrowbox.expiry", "borrowbox.loanactions",
    "borrowbox.adobe.fulfillment", "borrowbox.adobe.pdf",
}

-- Plugin files load and the offline (mocked network) self-checks pass.
-- Runs on the main thread; does no network or file writes.
function Troubleshoot.checkInstall()
    local problems = {}
    for _i, name in ipairs(MODULES) do
        local ok, err = pcall(require, name)
        if not ok then
            table.insert(problems, name .. ": " .. tostring(err):match("^[^\n]*"))
        end
    end
    for _i, name in ipairs({ "borrowbox.selfcheck_auth", "borrowbox.selfcheck_loans" }) do
        local ok, passed, detail = pcall(function() return require(name).run() end)
        if not (ok and passed) then
            table.insert(problems, name .. ": " .. tostring(detail or passed):match("^[^\n]*"))
        end
    end
    return #problems == 0, problems
end

-- The BorrowBox settings folder can be written to.
function Troubleshoot.checkStorage()
    local storage = require("borrowbox.storage")
    local ok_dir, dir_err = storage.ensureDataDirectory()
    if not ok_dir then return false, tostring(dir_err) end
    local probe = storage.getDataDirectory() .. "/.write-test"
    local written, write_err = storage.writeFile(probe, "ok\n")
    os.remove(probe)
    if not written then return false, tostring(write_err) end
    return true
end

-- Facts that help diagnose a report. Library address only, no account.
function Troubleshoot.facts()
    local Session = require("borrowbox.session")
    local Activation = require("borrowbox.activation")
    local preferences = require("borrowbox.preferences")
    local prefs = preferences.load()
    local creds = Session.loadCredentials()
    local function folder(p)
        return type(p) == "string" and lfs.attributes(p, "mode") == "directory" and "ok" or "missing"
    end
    local meta_ok, meta = pcall(dofile, (debug.getinfo(1, "S").source:sub(2):gsub("borrowbox/troubleshoot%.lua$", "_meta.lua")))
    return {
        plugin_version = meta_ok and type(meta) == "table" and meta.version or "unknown",
        library = creds and creds.library_url:gsub("^https://", "") or "none",
        signed_in = creds and "yes" or "no",
        adobe_activation = Activation.exists() and "yes" or "no",
        books_folder = folder(prefs.books_dir),
        acsm_folder = folder(prefs.download_dir),
    }
end

-- Network checks; blocking, meant for a subprocess. Returns a plain table.
function Troubleshoot.checkNetwork()
    local Session = require("borrowbox.session")
    local creds = Session.loadCredentials()
    local result = {}
    if not creds then
        result.connection_ok = nil
        result.connection = "skipped (not signed in, so no library address yet)"
        return result
    end

    local ok, message = require("borrowbox.selfcheck_client").run(creds.library_url)
    result.connection_ok = ok and true or false
    result.connection = tostring(message)

    if ok then
        local Auth = require("borrowbox.auth")
        local valid, err = Session.run(function(client)
            if Auth.verifySession(client) then return true end
            return nil, "session not accepted"
        end)
        result.signin_ok = valid and true or false
        result.signin = valid and "session OK"
            or (err == "signin_required" and "library rejected the saved card number / PIN" or tostring(err))
    end
    return result
end

return Troubleshoot
