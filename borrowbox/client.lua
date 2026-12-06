local http = require("socket.http")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local socket_url = require("socket.url")

-- Identify honestly as KOReader rather than impersonating a browser.
local DEFAULT_USER_AGENT = "KOReader BorrowBox plugin"
if type(socketutil.USER_AGENT) == "string" and socketutil.USER_AGENT ~= "" then
    DEFAULT_USER_AGENT = socketutil.USER_AGENT .. " BorrowBox/1.0"
end

local BorrowBoxClient = {}
BorrowBoxClient.__index = BorrowBoxClient

local function copyHeaders(headers)
    local result = {}
    for key, value in pairs(headers or {}) do
        result[string.lower(key)] = value
    end
    return result
end

local function saveCookie(jar, segment, expiry)
    local name, value, attributes =
        segment:match("^%s*([%w_%-]+)%s*=%s*([^;]*)(.*)$")

    if not name then return end

    value = value:match("^%s*(.-)%s*$")

    local max_age = attributes:match("[Mm]ax%-[Aa]ge%s*=%s*(-?%d+)")
    if value == "" or (max_age and tonumber(max_age) <= 0) then
        jar[name] = nil
        if expiry then expiry[name] = nil end
    else
        jar[name] = value
        if expiry then
            -- Remember when the cookie expires (session cookies: never set).
            expiry[name] = max_age and (os.time() + tonumber(max_age)) or nil
        end
    end
end

local function saveCookies(jar, headers, expiry)
    local raw = headers and (headers["set-cookie"] or headers["Set-Cookie"])

    if type(raw) == "table" then
        for _, value in ipairs(raw) do
            saveCookies(jar, { ["set-cookie"] = value }, expiry)
        end
        return
    end

    if type(raw) ~= "string" then return end

    -- Split combined Set-Cookie headers only at commas followed by
    -- a cookie-name=value pair. This preserves commas in Expires dates.
    raw = raw:gsub(",%s*([%w_%-]+)=", "\n%1=")

    for segment in raw:gmatch("[^\n]+") do
        saveCookie(jar, segment, expiry)
    end
end

local function cookieHeader(jar)
    local values = {}
    for name, value in pairs(jar) do
        values[#values + 1] = name .. "=" .. value
    end
    table.sort(values)
    return table.concat(values, "; ")
end

function BorrowBoxClient.new(config)
    assert(type(config) == "table", "BorrowBox config is required")
    assert(type(config.base_url) == "string" and config.base_url ~= "",
        "BorrowBox base URL is required")

    local parsed = socket_url.parse(config.base_url)
    assert(parsed and parsed.host and parsed.scheme == "https",
        "BorrowBox base URL must be a valid HTTPS URL")

    local self = setmetatable({}, BorrowBoxClient)
    self.config = config
    self.cookies = {}
    -- cookie name -> os.time() at which it expires (from Max-Age)
    self.cookie_expiry = {}
    self.base_host = parsed.host:lower()
    return self
end

-- Send one HTTPS request. `jar` is the cookie table to send and update,
-- or nil to send no cookies (used for third-party hosts).
function BorrowBoxClient:send(method, url, body, headers, jar)
    local request_headers = copyHeaders(headers)
    request_headers["user-agent"] = self.config.user_agent or DEFAULT_USER_AGENT
    request_headers["accept"] = request_headers["accept"] or "*/*"
    request_headers["connection"] = "keep-alive"
    -- LuaSocket does not decompress, so only accept uncompressed bodies.
    request_headers["accept-encoding"] = "identity"

    local cookies = jar and cookieHeader(jar) or ""
    if cookies ~= "" then
        request_headers["cookie"] = cookies
    end

    local response_chunks = {}
    local request = {
        url = url,
        method = method,
        headers = request_headers,
        sink = ltn12.sink.table(response_chunks),
        redirect = false,
    }

    if self.config.capture_tls then
        local https = require("ssl.https")
        local tls_params = {}
        if self.config.tls_protocol then
            tls_params.protocol = self.config.tls_protocol
        end
        local create = https.tcp(tls_params)
        self.last_tls_info = nil
        request.create = function()
            local connection = create()
            local original_connect = connection.connect
            connection.connect = function(conn, ...)
                local result = original_connect(conn, ...)
                local ok, info = pcall(conn.info, conn)
                if ok and type(info) == "table" then
                    self.last_tls_info = {
                        protocol = info.protocol,
                        cipher = info.cipher,
                        compression = info.compression,
                    }
                end
                return result
            end
            return connection
        end
    end

    if body ~= nil then
        assert(type(body) == "string", "Request body must be a string")
        request.source = ltn12.source.string(body)
        request_headers["content-length"] = tostring(#body)
    end

    local timeout_ok = pcall(function()
        socketutil:set_timeout(self.config.request_timeout or 30)
    end)
    if not timeout_ok then
        return nil, "Could not configure BorrowBox request timeout"
    end

    local called, result, status, response_headers, status_text =
        pcall(http.request, request)

    local reset_ok = pcall(function()
        socketutil:reset_timeout()
    end)

    local logger = require("logger")
    local where = socket_url.parse(url) or {}
    local safe_url = tostring(where.host) .. tostring(where.path or "/")
    if not reset_ok or not called or type(status) ~= "number" then
        local reason = not called and result or status
        logger.dbg("[BorrowBox] HTTP", method, safe_url, "failed:", tostring(reason))
        return nil, "Network request failed: " .. tostring(reason or "unknown error")
    end
    logger.dbg("[BorrowBox] HTTP", method, safe_url, "->", status)

    if jar then
        saveCookies(jar, response_headers,
            jar == self.cookies and self.cookie_expiry or nil)
    end

    return {
        status_code = status,
        headers = response_headers or {},
        body = table.concat(response_chunks),
        status_text = status_text,
    }
end

-- Request to the configured library host, carrying the session cookies.
function BorrowBoxClient:request(method, url, body, headers)
    local parsed = socket_url.parse(url)
    if not parsed or not parsed.host or
        parsed.scheme ~= "https" or parsed.host:lower() ~= self.base_host then
        return nil, "Invalid BorrowBox request URL"
    end
    return self:send(method, url, body, headers, self.cookies)
end

-- GET from another HTTPS host (e.g. the ACSM link on bolindadigital.com).
-- No BorrowBox cookies are sent. Follows up to 5 redirects.
function BorrowBoxClient:fetchExternal(url, headers)
    for _ = 1, 6 do
        local parsed = socket_url.parse(url)
        if not parsed or not parsed.host or parsed.scheme ~= "https" then
            return nil, "Refusing non-HTTPS download URL"
        end
        local response, err = self:send("GET", url, nil, headers, nil)
        if not response then return nil, err end
        local status = response.status_code
        if status < 300 or status >= 400 then
            return response
        end
        local location
        for name, value in pairs(response.headers) do
            if type(name) == "string" and name:lower() == "location" then
                location = value
            end
        end
        if type(location) ~= "string" or location == "" then
            return response
        end
        url = socket_url.absolute(url, location)
    end
    return nil, "Too many redirects"
end

function BorrowBoxClient:get(url, headers)
    return self:request("GET", url, nil, headers)
end

function BorrowBoxClient:post(url, body, headers)
    return self:request("POST", url, body, headers)
end

return BorrowBoxClient
