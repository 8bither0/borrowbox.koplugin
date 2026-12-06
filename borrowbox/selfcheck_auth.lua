local Auth = require("borrowbox.auth")

local M = {}

function M.run()
    local ok, message = Auth.authenticate(nil, "test", "test")
    if ok ~= false or message ~= "Invalid BorrowBox client" then
        return false, "Invalid client validation failed"
    end

    local client = {
        config = { base_url = "https://example.borrowbox.com" },
        get = function() return nil end,
        post = function() return nil end,
        cookies = {},
    }

    ok, message = Auth.authenticate(client, "", "test")
    if ok ~= false or message ~= "Username and password are required" then
        return false, "Empty username validation failed"
    end

    ok, message = Auth.authenticate(client, "test", "")
    if ok ~= false or message ~= "Username and password are required" then
        return false, "Empty password validation failed"
    end

    local calls = {}
    local mock = {
        config = { base_url = "https://example.borrowbox.com" },
        cookies = {},
    }

    function mock:get(url, headers)
        calls[#calls + 1] = { method = "GET", url = url, headers = headers }
        if url:match("/login$") then
            self.cookies["XSRF-TOKEN"] = "initial-token"
            return {
                status_code = 200,
                body = [[<html><script id="__NEXT_DATA__" type="application/json">{"props":{"siteContext":{"siteId":"test-site-123","locale":"en-GB"}}}</script></html>]],
            }
        end
        if url:match("/api/v1/credits$") then
            return { status_code = 200, body = "{}" }
        end
        return nil, "Unexpected GET URL"
    end

    function mock:post(url, body, headers)
        calls[#calls + 1] = { method = "POST", url = url, body = body, headers = headers }
        self.cookies["XSRF-TOKEN"] = "rotated-token"
        return { status_code = 200, body = "{}" }
    end

    ok, message = Auth.authenticate(mock, "test-user", "test-password")
    if not ok then
        return false, "Mock authentication failed: " .. tostring(message)
    end

    if #calls ~= 3 then
        return false, "Authentication made an unexpected number of requests"
    end
    if calls[1].method ~= "GET" or not calls[1].url:match("/login$") then
        return false, "Login page request was incorrect"
    end
    if calls[2].method ~= "POST" or not calls[2].url:match("/api/v1/auth/login$") then
        return false, "Login POST request was incorrect"
    end
    if calls[2].headers["x-xsrf-token"] ~= "initial-token" then
        return false, "Login POST did not use the initial XSRF token"
    end
    if calls[2].headers["app-siteId"] ~= "test-site-123" or
        calls[2].headers["app-language"] ~= "en-GB" then
        return false, "Login POST did not use discovered site configuration"
    end

    local JSON = require("json")
    local decoded, credentials = pcall(JSON.decode, calls[2].body)
    if not decoded or type(credentials) ~= "table" or
        credentials.username ~= "test-user" or
        credentials.password ~= "test-password" then
        return false, "Login POST credentials were not encoded correctly"
    end

    if calls[3].method ~= "GET" or not calls[3].url:match("/api/v1/credits$") then
        return false, "Session verification request was incorrect"
    end
    if calls[3].headers["x-xsrf-token"] ~= "rotated-token" then
        return false, "Session verification did not use the rotated XSRF token"
    end
    if calls[3].headers["app-siteId"] ~= "test-site-123" or
        calls[3].headers["app-language"] ~= "en-GB" then
        return false, "Credits request did not use discovered site configuration"
    end
    if type(mock.site_config) ~= "table" or
        mock.site_config.site_id ~= "test-site-123" or
        mock.site_config.locale ~= "en-GB" then
        return false, "Discovered site configuration was not retained on the client"
    end

    local verify_calls = {}
    local verify_mock = {
        config = { base_url = "https://example.borrowbox.com" },
        cookies = { ["XSRF-TOKEN"] = "session-token" },
        site_config = {
            site_id = "another-site-456",
            locale = "en-GB",
        },
    }

    function verify_mock:get(url, headers)
        verify_calls[#verify_calls + 1] = { url = url, headers = headers }
        return { status_code = 200, body = "{}" }
    end

    ok, message = Auth.verifySession(verify_mock)
    if not ok then
        return false, "Mock session verification failed: " .. tostring(message)
    end
    if #verify_calls ~= 1 or
        verify_calls[1].headers["app-siteId"] ~= "another-site-456" or
        verify_calls[1].headers["app-language"] ~= "en-GB" then
        return false, "Session verification did not use retained site configuration"
    end

    return true, "Dynamic site discovery, login, and session verification passed"
end

return M
