-- Loan due dates, for the optional "delete books when the loan ends" setting.
--
-- expiry.json maps loan id -> due time (seconds). It is updated every time
-- the loan list is fetched or a book is downloaded, so renewals extend it.
-- A book is only ever considered expired when we have a recorded due date
-- for its loan and that date has passed; unknown loans are never touched.

local json = require("json")
local storage = require("borrowbox.storage")

local Expiry = {}

local function path()
    return storage.getDataDirectory() .. "/expiry.json"
end

function Expiry.load()
    local file = io.open(path(), "rb")
    if not file then return {} end
    local contents = file:read("*a")
    file:close()
    local ok, data = pcall(json.decode, contents or "")
    if ok and type(data) == "table" then return data end
    return {}
end

local function save(data)
    local ok_dir = storage.ensureDataDirectory()
    if not ok_dir then return false end
    local ok, encoded = pcall(json.encode, data)
    if not ok then return false end
    return storage.writeFile(path(), encoded .. "\n")
end

-- Due time in seconds for a loan table from BorrowBox, if known.
function Expiry.dueTime(loan)
    if type(loan) == "table" and type(loan.endDate) == "number" and loan.endDate > 0 then
        return math.floor(loan.endDate / 1000)
    end
end

-- Record (or update after a renewal) the due dates of these loans.
function Expiry.record(loans)
    local data = Expiry.load()
    local changed = false
    for _i, loan in ipairs(loans or {}) do
        local due = Expiry.dueTime(loan)
        if due and loan.id ~= nil and data[tostring(loan.id)] ~= due then
            data[tostring(loan.id)] = due
            changed = true
        end
    end
    if changed then save(data) end
end

-- Forget due dates of loans that are no longer on the loan list and have no
-- downloaded book recorded (nothing left to delete). Returns the number
-- forgotten.
function Expiry.prune(loans)
    local Downloads = require("borrowbox.downloads")
    local current = {}
    for _i, loan in ipairs(loans or {}) do
        if loan.id ~= nil then current[tostring(loan.id)] = true end
    end
    local index = Downloads.loadIndex()
    local data = Expiry.load()
    local removed = 0
    for loan_id in pairs(data) do
        if not current[loan_id] and index["loan:" .. loan_id] == nil then
            data[loan_id] = nil
            removed = removed + 1
        end
    end
    if removed > 0 then save(data) end
    return removed
end

-- Downloaded books whose loan has ended: list of { loan_id, path }.
function Expiry.expiredBooks(now)
    now = now or os.time()
    local Downloads = require("borrowbox.downloads")
    local data = Expiry.load()
    local found = {}
    for loan_id, due in pairs(data) do
        if type(due) == "number" and due <= now then
            local book = Downloads.findExisting(loan_id)
            if book then
                table.insert(found, { loan_id = loan_id, path = book })
            end
        end
    end
    return found
end

-- A loan was returned early: treat it as ended now.
function Expiry.markEnded(loan_id)
    local data = Expiry.load()
    data[tostring(loan_id)] = os.time()
    save(data)
end

-- Forget a loan once its book has been dealt with.
function Expiry.forget(loan_id)
    local data = Expiry.load()
    if data[tostring(loan_id)] ~= nil then
        data[tostring(loan_id)] = nil
        save(data)
    end
end

return Expiry
