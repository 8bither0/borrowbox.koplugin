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

    -- Current My Loans page: loans grouped by format, dates in seconds.
    local buckets_client = {
        config = { base_url = "https://example.borrowbox.com" },
        get = function()
            return {
                status_code = 200,
                body = [[<script id="__NEXT_DATA__">{"props":{"pageProps":{"dehydratedState":{"queries":[
                    {"queryKey":["get","/v3/loans/history/buckets",{}],"state":{"data":{"slots":[
                        {"items":[{"loan":{"loanId":"999"},"product":{"title":"Old"}}]}]}}},
                    {"queryKey":["get","/v3/loans/buckets",{}],"state":{"data":{"slots":[
                        {"key":"EBOOKS","items":[{"loan":{"loanId":"456","startDate":1797751487,"endDate":1799539200,"renewalsLeft":1,"productExpired":false},
                            "product":{"title":"Bucket Book","productId":"B_456","loanFormat":"eBooks","downloadProtection":"encryptedAcs","series":{"name":"Saga","number":2}}}]},
                        {"key":"EAUDIOBOOKS","items":[{"loan":{"loanId":"789","endDate":1799539200},
                            "product":{"title":"Listen","loanFormat":"eAudiobooks"}}]}]}}}]}}}}</script>]],
            }
        end,
    }

    loans, err = Loans.getActiveLoans(buckets_client)
    if not loans or #loans ~= 2 then
        return false, "Current My Loans format failed: " .. tostring(err or (loans and #loans))
    end
    local book, audio = loans[1], loans[2]
    if book.id ~= "456" or book.endDate ~= 1799539200000 or book.startDate ~= 1797751487000
        or book.renewalsLeft ~= 1 or Loans.title(book) ~= "Bucket Book"
        or book.product.seriesName ~= "Saga" or book.product.seriesNumber ~= 2 then
        return false, "Current My Loans format: loan fields were not converted"
    end
    if not Loans.isDownloadable(book) or Loans.isDownloadable(audio) then
        return false, "Current My Loans format: eBook detection failed"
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
