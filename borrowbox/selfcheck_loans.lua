local Loans = require("borrowbox.loans")

local M = {}

function M.run()
    local html = [[
<html>
<script id="__NEXT_DATA__" type="application/json">
{
    "props": {
        "pageProps": {
            "dehydratedState": {
                "queries": [
                    {
                        "queryKey": ["activeLoansAndReserves", {}],
                        "state": {
                            "data": {
                                "loans": [
                                    {
                                        "id": "123",
                                        "loanType": "loan",
                                        "renewalsLeft": 1,
                                        "product": {
                                            "title": "Test Book",
                                            "productId": "TEST_123",
                                            "isbn": "1234567890"
                                        }
                                    }
                                ]
                            }
                        }
                    }
                ]
            }
        }
    }
}
</script>
</html>
]]

    local calls = {}
    local mock = {
        config = {
            base_url = "https://example.borrowbox.com/",
        },
    }

    function mock:get(url, headers)
        calls[#calls + 1] = {
            url = url,
            headers = headers,
        }
        return {
            status_code = 200,
            body = html,
        }
    end

    local loans, err = Loans.getActiveLoans(mock)

    if not loans then
        return false, "Mock loan retrieval failed: " .. tostring(err)
    end

    if #loans ~= 1 then
        return false, "Expected one active loan"
    end

    if loans[1].id ~= "123" or
        loans[1].product.title ~= "Test Book" then
        return false, "Loan record fields were not preserved"
    end

    if #calls ~= 1 or
        calls[1].url ~= "https://example.borrowbox.com/home/my-loans" then
        return false, "My Loans request URL was incorrect"
    end

    if calls[1].headers["accept"] ~= "text/html,application/xhtml+xml" then
        return false, "My Loans request did not include the expected Accept header"
    end

    local http_error_client = {
        config = { base_url = "https://example.borrowbox.com" },
        get = function()
            return { status_code = 403, body = "" }
        end,
    }

    loans, err = Loans.getActiveLoans(http_error_client)
    if loans ~= nil or not tostring(err):match("HTTP 403") then
        return false, "HTTP error handling failed"
    end

    local missing_data_client = {
        config = { base_url = "https://example.borrowbox.com" },
        get = function()
            return {
                status_code = 200,
                body = "<html><body>No Next.js data</body></html>",
            }
        end,
    }

    loans, err = Loans.getActiveLoans(missing_data_client)
    if loans ~= nil or not tostring(err):match("Next.js page data") then
        return false, "Missing Next.js data handling failed"
    end

    local missing_query_client = {
        config = { base_url = "https://example.borrowbox.com" },
        get = function()
            return {
                status_code = 200,
                body = [[<script id="__NEXT_DATA__">{"props":{"pageProps":{"dehydratedState":{"queries":[]}}}}</script>]],
            }
        end,
    }

    loans, err = Loans.getActiveLoans(missing_query_client)
    if loans ~= nil or not tostring(err):match("Could not find active loans") then
        return false, "Missing active loans query handling failed"
    end

    return true, "Active loan retrieval and error handling passed"
end

return M
