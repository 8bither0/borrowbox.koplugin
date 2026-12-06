-- Persistent BorrowBox session with automatic re-authentication.
--
-- The BorrowBox `session` cookie lasts about 12 hours and there is no
-- refresh token, so staying signed in means re-authenticating with the
-- saved credentials when the session has expired. All functions here are
-- UI-free and blocking, so they are meant to run inside a subprocess.
--
-- Files in the BorrowBox data directory (settings/borrowbox/):
--   session.json      library URL, cookies, site config, expiry time
--   credentials.json  username and password, saved after a successful sign in
--                     (plain text, like other KOReader plugins' credentials)
--   loans.json        last fetched loan list (for the loans page)

local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local storage = require("borrowbox.storage")

local Session = {}

-- Re-authenticate this many seconds before the cookie actually expires.
local EXPIRY_MARGIN = 10 * 60

local function path(name)
    return storage.getDataDirectory() .. "/" .. name
end

local function readJson(name)
    local file = io.open(path(name), "rb")
    if not file then return nil end
    local contents = file:read("*a")
    file:close()
    local ok, data = pcall(json.decode, contents or "")
    if ok and type(data) == "table" then return data end
end

local function writeJson(name, data)
    local ok_dir, dir_err = storage.ensureDataDirectory()
    if not ok_dir then return nil, dir_err end
    local ok, encoded = pcall(json.encode, data)
    if not ok then return nil, "Could not encode " .. name end
    return storage.writeFile(path(name), encoded .. "\n")
end

local function remove(name)
    if lfs.attributes(path(name), "mode") == "file" then
        os.remove(path(name))
    end
end

---------------------------------------------------------------------------
-- Stored state
---------------------------------------------------------------------------

function Session.load()
    local data = readJson("session.json")
    if data and type(data.library_url) == "string" and type(data.cookies) == "table" then
        return data
    end
end

function Session.loadCredentials()
    local data = readJson("credentials.json")
    if data and type(data.library_url) == "string"
        and type(data.username) == "string" and data.username ~= ""
        and type(data.password) == "string" and data.password ~= "" then
        return data
    end
end

function Session.hasCredentials()
    return Session.loadCredentials() ~= nil
end

function Session.signOut()
    remove("session.json")
    remove("credentials.json")
    remove("loans.json")
end

-- Last fetched loan list, so the loans page opens instantly and offline.
-- `fetched_at` defaults to now; pass the old value when only updating the
-- list locally (after a renewal or return).
function Session.saveCachedLoans(loans, fetched_at)
    return writeJson("loans.json", { fetched_at = fetched_at or os.time(), loans = loans })
end

function Session.loadCachedLoans()
    local data = readJson("loans.json")
    if data and type(data.loans) == "table" and type(data.fetched_at) == "number" then
        return data
    end
end

local function saveFromClient(client)
    local expires_at = client.cookie_expiry and client.cookie_expiry["session"]
    return writeJson("session.json", {
        library_url = client.config.base_url,
        cookies = client.cookies,
        site_id = client.site_config and client.site_config.site_id,
        locale = client.site_config and client.site_config.locale,
        expires_at = expires_at,
    })
end

---------------------------------------------------------------------------
-- Authentication
---------------------------------------------------------------------------

-- Sign in with explicit credentials; on success save session + credentials.
function Session.signIn(library_url, username, password)
    local Client = require("borrowbox.client")
    local Auth = require("borrowbox.auth")
    local client = Client.new({ base_url = library_url })
    local ok, err = Auth.authenticate(client, username, password)
    if not ok then return nil, err end

    local saved, save_err = saveFromClient(client)
    if not saved then return nil, save_err end

    -- A different account (or library): its loan list is not ours.
    local previous = Session.loadCredentials()
    if previous and (previous.library_url ~= library_url or previous.username ~= username) then
        remove("loans.json")
    end
    writeJson("credentials.json", {
        library_url = library_url,
        username = username,
        password = password,
    })
    return client
end

local function reauthenticate()
    local creds = Session.loadCredentials()
    if not creds then
        return nil, "signin_required"
    end
    local logger = require("logger")
    logger.info("[BorrowBox] session expired or rejected; signing in again with saved details")
    local client, err = Session.signIn(creds.library_url, creds.username, creds.password)
    if client then
        logger.info("[BorrowBox] automatic sign-in succeeded")
    else
        logger.warn("[BorrowBox] automatic sign-in failed:", tostring(err))
    end
    if not client then
        -- A rejected password (e.g. changed PIN) needs the user; network
        -- errors are reported as-is so a retry can succeed later.
        if type(err) == "string" and err:find("login returned HTTP 4", 1, true) then
            return nil, "signin_required"
        end
        return nil, err
    end
    return client
end

local function clientFromSaved(saved)
    local Client = require("borrowbox.client")
    local client = Client.new({ base_url = saved.library_url })
    for name, value in pairs(saved.cookies) do
        client.cookies[name] = value
    end
    if saved.expires_at then
        client.cookie_expiry["session"] = saved.expires_at
    end
    client.site_config = { site_id = saved.site_id, locale = saved.locale }
    return client
end

local function isFresh(saved)
    return type(saved) == "table"
        and type(saved.expires_at) == "number"
        and saved.expires_at - EXPIRY_MARGIN > os.time()
        and type(saved.site_id) == "string"
end

-- Return an authenticated client, renewing the session if needed.
-- Fails with "signin_required" when the user must sign in.
function Session.getClient()
    local saved = Session.load()
    if isFresh(saved) then
        return clientFromSaved(saved), false
    end
    local client, err = reauthenticate()
    return client, err, true
end

-- Run `task(client)` with an authenticated client. `task` returns a result
-- or nil, error. If it fails on a session we did not just create, check
-- whether the session is still valid; if not, sign in again and retry once.
function Session.run(task)
    local client, err, fresh_login = Session.getClient()
    if not client then return nil, err end

    local result, task_err = task(client)
    if result == nil and not fresh_login then
        local Auth = require("borrowbox.auth")
        local valid = Auth.verifySession(client)
        if not valid then
            client, err = reauthenticate()
            if not client then return nil, err end
            result, task_err = task(client)
        end
    end

    -- Persist any refreshed cookies (e.g. a rotated XSRF token).
    saveFromClient(client)
    return result, task_err
end

return Session
