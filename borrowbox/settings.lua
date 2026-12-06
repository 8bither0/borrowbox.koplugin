local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local PathChooser = require("ui/widget/pathchooser")
local UIManager = require("ui/uimanager")
local preferences = require("borrowbox.preferences")
local _ = require("gettext")
local T = require("ffi/util").template

local Settings = {}

-- Set by main.lua (the plugin instance).
Settings.plugin = nil

local function showError(message)
    UIManager:show(InfoMessage:new({ text = tostring(message) }))
end

local function saveValues(values)
    local ok, err = preferences.save(values)
    if not ok then
        showError(err or _("Could not save BorrowBox settings"))
        return false
    end
    return true
end

-- Run `task` in a subprocess. `task` returns a Lua table, which is passed
-- back JSON-encoded; `on_done(result)` is called with the decoded table.
local runTaskNow

local function runTask(message, task, on_done)
    -- Every task needs the network: let KOReader turn Wi-Fi on (or prompt)
    -- first, then run. This is a no-op when already online.
    local NetworkMgr = require("ui/network/manager")
    NetworkMgr:runWhenOnline(function()
        runTaskNow(message, task, on_done)
    end)
end

runTaskNow = function(message, task, on_done)
    local JSON = require("json")
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local completed, encoded = Trapper:dismissableRunInSubprocess(function()
            local ok, result = xpcall(task, debug.traceback)
            if not ok then
                result = { ok = false, error = tostring(result) }
            end
            local enc_ok, text = pcall(JSON.encode, result)
            if not enc_ok then
                return JSON.encode({ ok = false, error = "Could not encode result: " .. tostring(text) })
            end
            return text
        end, message, true)

        if not completed then return end

        local ok, result = pcall(JSON.decode, encoded or "")
        if not ok or type(result) ~= "table" then
            showError(_("BorrowBox task returned no usable result."))
            return
        end
        if result.ok == false then
            require("logger").warn("[BorrowBox]", message:match("^[^\n]*"), "failed:", tostring(result.error))
        end
        local done_ok, done_err = xpcall(on_done, debug.traceback, result)
        if not done_ok then
            require("logger").warn("[BorrowBox]", done_err)
            showError(_("BorrowBox error:\n") .. tostring(done_err):match("^[^\n]*"))
        end
    end)
end

---------------------------------------------------------------------------
-- Download options
---------------------------------------------------------------------------

local function directoryItem(key, kind, label)
    return {
        text_func = function()
            local values = preferences.load()
            return label .. ": " .. values[key]
        end,
        callback = function(touchmenu)
            local values = preferences.load()
            local start_path = preferences.getDirectoryStartPath(kind, values)
            UIManager:show(PathChooser:new({
                title = _("Choose a folder"),
                path = start_path,
                select_directory = true,
                select_file = false,
                show_files = false,
                onConfirm = function(path)
                    local valid, err = preferences.validateDirectory(path)
                    if not valid then
                        showError(err)
                        return
                    end
                    values[key] = path
                    if saveValues(values) and touchmenu then
                        touchmenu:updateItems()
                    end
                end,
            }))
        end,
        keep_menu_open = true,
    }
end

local function toggleItem(key, label, help_text)
    return {
        text = label,
        help_text = help_text,
        checked_func = function()
            return preferences.load()[key]
        end,
        callback = function()
            local values = preferences.load()
            values[key] = not values[key]
            saveValues(values)
        end,
    }
end

-- Download options: where files go, then what happens to them.
function Settings:getDownloadItems()
    return {
        directoryItem("books_dir", "books", _("Books")),
        directoryItem("download_dir", "download", _("ACSM files")),
        toggleItem("open_after_download", _("Auto open book after download"),
            _("Open the book automatically, a second after it has been downloaded. When off, you can choose to open it from the download message.")),
        toggleItem("delete_acsm", _("Delete ACSM file after download"),
            _("The ACSM file is a small ticket used to download the book. It is only deleted once the book has been saved successfully.")),
        toggleItem("manage_loans", _("Manage loan periods"),
            _("Shows due dates and renewals left, and adds Renew and Return to each loan's details.\n\nDownloaded books (and their reading progress) are deleted from this device when their loan ends, or when you return them here. A book that is open at the time is deleted the next time KOReader starts or you refresh your loans.\n\nWhen off, due dates are hidden and downloaded books are kept.")),
    }
end

---------------------------------------------------------------------------
-- Sign in
---------------------------------------------------------------------------

-- Turn a sign-in failure into something a user can act on. The original
-- message is kept in brackets for bug reports.
local function explainSignInError(err, library_url)
    err = tostring(err or _("Unknown error"))
    local text
    if err:find("login returned HTTP 4", 1, true) then
        text = _("Your library did not accept this card number and PIN. Please check them and try again.")
    elseif err:find("Network request failed", 1, true) then
        text = _("Could not connect to ") .. tostring(library_url):gsub("^https://", "")
            .. _(". Please check the library address and your internet connection.")
    elseif err:find("Login page returned HTTP", 1, true) or err:find("Next.js", 1, true)
        or err:find("siteContext", 1, true) or err:find("login page", 1, true) then
        text = _("This does not look like a BorrowBox library address. It is usually yourlibrary.borrowbox.com.")
    end
    return text and (text .. "\n\n(" .. err .. ")") or err
end

-- Show the sign-in dialog; call `on_success()` after a verified sign-in.
-- `reason`, if given, is shown above the fields (e.g. why sign-in is needed).
local function signIn(on_success, reason)
    local MultiInputDialog = require("ui/widget/multiinputdialog")
    local saved = preferences.load()
    local dialog

    dialog = MultiInputDialog:new{
        title = _("BorrowBox sign in"),
        fields = {
            {
                text = saved.library_url or "",
                hint = _("Library address, e.g. yourlibrary.borrowbox.com"),
                description = reason,
            },
            {
                text = saved.username or "",
                hint = _("Library card number / username"),
            },
            {
                text = "",
                hint = _("PIN / password"),
                text_type = "password",
            },
        },
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("Sign in"),
                is_enter_default = true,
                callback = function()
                    local fields = dialog:getFields()
                    UIManager:close(dialog)

                    local library_url = (fields[1] or ""):gsub("^%s+", ""):gsub("[%s/]+$", "")
                    local username = (fields[2] or ""):gsub("^%s+", ""):gsub("%s+$", "")
                    local password = fields[3] or ""

                    if library_url ~= "" and not library_url:match("^https?://") then
                        library_url = "https://" .. library_url
                    end
                    library_url = library_url:gsub("^http://", "https://")
                    if not library_url:match("^https://[%w%.%-]+$") then
                        showError(_("Please enter your library's BorrowBox address, e.g. yourlibrary.borrowbox.com"))
                        return
                    end
                    if username == "" or password == "" then
                        showError(_("Please enter your card number / username and PIN / password."))
                        return
                    end

                    local values = preferences.load()
                    values.library_url = library_url
                    values.username = username
                    if not saveValues(values) then return end

                    runTask(_("Signing in to BorrowBox…"), function()
                        local Session = require("borrowbox.session")
                        local client, err = Session.signIn(library_url, username, password)
                        return { ok = client ~= nil, error = err }
                    end, function(result)
                        password = nil
                        if not result.ok then
                            showError(_("BorrowBox sign-in failed:\n") .. explainSignInError(result.error, library_url))
                            return
                        end
                        if on_success then
                            on_success()
                        else
                            UIManager:show(InfoMessage:new{ text = _("Signed in to BorrowBox."), timeout = 2 })
                        end
                    end)
                end,
            },
        }},
    }

    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

---------------------------------------------------------------------------
-- Books
---------------------------------------------------------------------------

-- Why the sign-in dialog appeared, when a saved login was rejected
-- (first-time sign-in needs no explanation).
local function signInReason()
    if require("borrowbox.session").hasCredentials() then
        return _("Your saved card number or PIN was not accepted (for example, after a PIN change). Please sign in again.")
    end
end

local function refreshFileBrowser()
    local plugin = Settings.plugin
    local chooser = plugin and plugin.ui and plugin.ui.file_chooser
    if chooser then chooser:refreshPath() end
end

local function openBook(touchmenu, path)
    if touchmenu then touchmenu:closeMenu() end
    UIManager:nextTick(function()
        local ReaderUI = require("apps/reader/readerui")
        if ReaderUI.instance then
            ReaderUI.instance:switchDocument(path)
        else
            ReaderUI:showReader(path)
        end
    end)
end

---------------------------------------------------------------------------
-- Loans page
--
-- "My loans" is an ordinary submenu (sub_item_table_func), so it works with
-- KOReader's TouchMenu and with menu replacements such as ZenOS. It opens
-- instantly from the last fetched list (cached on disk); the Refresh item
-- fetches from BorrowBox and replaces the page contents in place.
---------------------------------------------------------------------------

-- The book open in the reader, if any.
local function openFile()
    local ok_rui, ReaderUI = pcall(require, "apps/reader/readerui")
    if ok_rui and ReaderUI.instance and ReaderUI.instance.document then
        return ReaderUI.instance.document.file
    end
end

-- Delete a downloaded book unless it is open. Returns true if deleted.
local function deleteBook(path, loan_id)
    if path == openFile() or not os.remove(path) then return false end
    -- Same clean-up as KOReader's own file manager delete.
    pcall(function() require("docsettings").updateLocation(path) end)
    pcall(function() require("readhistory"):fileDeleted(path) end)
    pcall(function() require("readcollection"):removeItem(path) end)
    pcall(function() require("ui/widget/booklist").resetBookInfoCache(path) end)
    require("borrowbox.expiry").forget(loan_id)
    return true
end

-- Delete downloaded books whose loan has ended (Manage loan periods).
-- Runs on the main thread; returns the number of books removed.
function Settings.deleteExpiredBooks()
    if not preferences.load().manage_loans then return 0 end
    local Expiry = require("borrowbox.expiry")
    local removed = {}
    for _i, book in ipairs(Expiry.expiredBooks()) do
        if deleteBook(book.path, book.loan_id) then
            table.insert(removed, (book.path:match("([^/]+)$")))
        end
    end
    if #removed > 0 then
        refreshFileBrowser()
        UIManager:show(InfoMessage:new{
            text = _("These BorrowBox loans have ended, so the books were removed:\n")
                .. table.concat(removed, "\n"),
        })
    end
    return #removed
end

local fetchLoans -- forward declarations
local buildLoanItems

local function isLoansPage(menu)
    return type(menu) == "table" and type(menu.item_table) == "table"
        and menu.item_table.borrowbox_loans == true
end

-- Rebuild the loans page from the cache if it is the page being shown.
local function refreshLoansPage(menu)
    if isLoansPage(menu) and type(menu.updateItems) == "function" then
        menu.item_table = buildLoanItems()
        menu:updateItems()
    end
end

-- After a successful download: either open the book automatically after a
-- one-second notice, or offer Open book / Close.
function Settings.showDownloaded(menu, output_path)
    local message = _("Book downloaded:\n") .. output_path
    if preferences.load().open_after_download then
        -- Show the confirmation briefly, then open (sooner if tapped).
        local opened = false
        UIManager:show(InfoMessage:new{
            text = message,
            timeout = 1,
            dismiss_callback = function()
                if opened then return end
                opened = true
                UIManager:nextTick(function() openBook(menu, output_path) end)
            end,
        })
    else
        UIManager:show(ConfirmBox:new{
            text = message,
            ok_text = _("Open book"),
            cancel_text = _("Close"),
            ok_callback = function() openBook(menu, output_path) end,
        })
    end
end

local function downloadLoan(menu, loan, replace_path)
    local prefs = preferences.load()

    runTask(_("Downloading and decrypting book…\nThis can take a minute."), function()
        local Session = require("borrowbox.session")
        local Activation = require("borrowbox.activation")
        local Downloads = require("borrowbox.downloads")
        require("borrowbox.expiry").record({ loan })

        -- One-off anonymous Adobe activation, created on first use.
        local activation, act_err = Activation.load()
        if not activation then
            activation, act_err = Activation.create()
        end
        if not activation then
            return { ok = false, error = "Adobe activation failed: " .. tostring(act_err) }
        end

        local acsm_path, dl_err = Session.run(function(client)
            return Downloads.downloadAcsm(client, loan, prefs.download_dir)
        end)
        if not acsm_path then
            return { ok = false, error = dl_err, signin_required = dl_err == "signin_required" }
        end

        local result, ful_err = Downloads.fulfil(acsm_path, prefs.books_dir, activation, {
            loan_id = loan.id,
            delete_acsm = prefs.delete_acsm,
            replace_path = replace_path,
        })
        if not result then
            return { ok = false, error = ful_err, acsm_path = acsm_path }
        end
        return { ok = true, output_path = result.output_path }
    end, function(result)
        refreshFileBrowser()

        if not result.ok then
            if result.signin_required then
                signIn(function() downloadLoan(menu, loan, replace_path) end, signInReason())
                return
            end
            local text = _("Download failed:\n") .. tostring(result.error or _("Unknown error"))
            if result.acsm_path then
                text = text .. "\n\n" .. _("The ACSM file was kept so you can retry:\n") .. result.acsm_path
            end
            showError(text)
            return
        end

        refreshLoansPage(menu)
        Settings.showDownloaded(menu, result.output_path)
    end)
end

-- Update the saved loan list after a renewal or return, keeping its
-- "updated" time. `change(loans)` edits the list in place.
local function updateCachedLoans(change)
    local Session = require("borrowbox.session")
    local cache = Session.loadCachedLoans()
    if not cache then return end
    change(cache.loans)
    Session.saveCachedLoans(cache.loans, cache.fetched_at)
end

local function loanTitle(loan)
    return require("borrowbox.loans").title(loan)
end

local function formatDue(loan)
    local due = require("borrowbox.expiry").dueTime(loan)
    return due and os.date("%d %b %Y", due) or _("unknown")
end

local function renewLoan(menu, loan)
    runTask(_("Renewing loan…"), function()
        local Session = require("borrowbox.session")
        local LoanActions = require("borrowbox.loanactions")
        local updated, err = Session.run(function(client)
            return LoanActions.renew(client, loan)
        end)
        if not updated then
            return { ok = false, error = err, signin_required = err == "signin_required" }
        end
        return { ok = true, loan = updated }
    end, function(result)
        if not result.ok then
            if result.signin_required then
                signIn(function() renewLoan(menu, loan) end, signInReason())
                return
            end
            showError(_("Could not renew this loan:\n") .. tostring(result.error or _("Unknown error")))
            return
        end
        local updated = result.loan
        if type(updated.endDate) ~= "number" then
            -- Renewed, but the reply had no new date: fetch the list.
            fetchLoans(menu)
            return
        end
        for _i, key in ipairs({ "endDate", "startDate", "renewalsLeft" }) do
            if updated[key] ~= nil then loan[key] = updated[key] end
        end
        updateCachedLoans(function(loans)
            for _i, cached in ipairs(loans) do
                if cached.id == loan.id then
                    cached.endDate, cached.startDate, cached.renewalsLeft =
                        loan.endDate, loan.startDate, loan.renewalsLeft
                end
            end
        end)
        require("borrowbox.expiry").record({ loan })
        require("logger").info("[BorrowBox] Renewed loan", loan.id, "now due", formatDue(loan))
        refreshLoansPage(menu)
        UIManager:show(InfoMessage:new{
            text = T(_("Renewed. %1 is now due %2."), loanTitle(loan), formatDue(loan)),
        })
    end)
end

local function returnLoan(menu, loan)
    runTask(_("Returning loan…"), function()
        local Session = require("borrowbox.session")
        local LoanActions = require("borrowbox.loanactions")
        local done, err = Session.run(function(client)
            return LoanActions.returnLoan(client, loan)
        end)
        if not done then
            return { ok = false, error = err, signin_required = err == "signin_required" }
        end
        return { ok = true }
    end, function(result)
        if not result.ok then
            if result.signin_required then
                signIn(function() returnLoan(menu, loan) end, signInReason())
                return
            end
            showError(_("Could not return this loan:\n") .. tostring(result.error or _("Unknown error")))
            return
        end
        updateCachedLoans(function(loans)
            for i = #loans, 1, -1 do
                if loans[i].id == loan.id then table.remove(loans, i) end
            end
        end)
        require("logger").info("[BorrowBox] Returned loan", loan.id)
        local Expiry = require("borrowbox.expiry")
        local text = T(_("Returned %1 to the library."), loanTitle(loan))
        local path = require("borrowbox.downloads").findExisting(loan.id)
        if not path then
            Expiry.forget(loan.id)
        elseif deleteBook(path, loan.id) then
            text = text .. "\n\n" .. _("The downloaded book was deleted from this device.")
            refreshFileBrowser()
        else
            -- Open in the reader: delete it with the ended loans next time.
            Expiry.markEnded(loan.id)
            text = text .. "\n\n" .. _("The book is open, so it will be deleted the next time KOReader starts or you refresh your loans.")
        end
        refreshLoansPage(menu)
        UIManager:show(InfoMessage:new{ text = text })
    end)
end

-- Renew / Return buttons (Manage loan periods only).
local function loanActionButtons(menu, loan, on_device)
    local renew = { text = _("Renew"), enabled = true }
    if loan.productExpired then
        renew = { text = _("Can't renew – title withdrawn"), enabled = false }
    elseif loan.renewalsLeft == 0 then
        renew = { text = _("No renewals left"), enabled = false }
    end
    renew.callback = function()
        UIManager:show(ConfirmBox:new{
            text = T(_("Renew %1?\n\nIt is due %2. Renewals left: %3."),
                loanTitle(loan), formatDue(loan), tostring(loan.renewalsLeft or "?")),
            ok_text = _("Renew"),
            ok_callback = function() renewLoan(menu, loan) end,
        })
    end
    local give_back = {
        text = _("Return"),
        callback = function()
            UIManager:show(ConfirmBox:new{
                text = T(_("Return %1 to the library?"), loanTitle(loan))
                    .. (on_device and ("\n\n" .. _("The downloaded book will be deleted from this device.")) or ""),
                ok_text = _("Return"),
                ok_callback = function() returnLoan(menu, loan) end,
            })
        end,
    }
    return { renew, give_back }
end

local function showLoanDetails(menu, loan)
    local Covers = require("borrowbox.covers")
    local Downloads = require("borrowbox.downloads")
    local LoanDetails = require("borrowbox.loandetails")
    local Loans = require("borrowbox.loans")

    local on_device = Downloads.findExisting(loan.id)
    local downloadable = Loans.isDownloadable(loan)
    local row = {}
    if on_device then
        table.insert(row, {
            text = _("Open"),
            callback = function() openBook(menu, on_device) end,
        })
    end
    if downloadable then
        table.insert(row, {
            text = on_device and _("Download again") or _("Download"),
            callback = function() downloadLoan(menu, loan, on_device) end,
        })
    end

    local manage = preferences.load().manage_loans
    local rows = {}
    if #row > 0 then table.insert(rows, row) end
    if manage then table.insert(rows, loanActionButtons(menu, loan, on_device)) end

    UIManager:show(LoanDetails:new{
        loan = loan,
        cover_path = Covers.cached(loan),
        on_device = on_device,
        show_due = manage,
        buttons = #rows > 0 and rows or nil,
    })
end

buildLoanItems = function()
    local Session = require("borrowbox.session")
    local Downloads = require("borrowbox.downloads")
    local Loans = require("borrowbox.loans")
    local cache = Session.loadCachedLoans()
    local items = { borrowbox_loans = true }

    table.insert(items, {
        text = cache
            and (_("Refresh") .. "  ·  " .. _("updated ") .. os.date("%d %b %H:%M", cache.fetched_at))
            or _("Load my loans"),
        keep_menu_open = true,
        callback = function(menu) fetchLoans(menu) end,
        separator = true,
    })

    -- Loans past their due date have been returned automatically; hide them
    -- straight away rather than waiting for the next refresh.
    local Expiry = require("borrowbox.expiry")
    local now = os.time()
    local current = {}
    for _i, loan in ipairs(cache and cache.loans or {}) do
        local due = Expiry.dueTime(loan)
        if not due or due > now then table.insert(current, loan) end
    end

    if cache and #current == 0 then
        table.insert(items, {
            text = _("You have no active loans."),
            enabled_func = function() return false end,
        })
    end

    -- Due dates are only shown with Manage loan periods on; everyone else
    -- just sees the books.
    local show_due = preferences.load().manage_loans
    for _i, loan in ipairs(current) do
        -- Status first, so it stays visible when a long row is cut off with
        -- "…": "✓ 24 Dec · Title – Author" (✓ = on this device).
        local prefix = ""
        if Downloads.findExisting(loan.id) then
            prefix = "✓ "
        end
        local due = Expiry.dueTime(loan)
        if not Loans.isDownloadable(loan) then
            prefix = prefix .. _("Not an eBook") .. " · "
        elseif due and show_due then
            prefix = prefix .. os.date("%d %b", due) .. " · "
        end
        local authors = Loans.authors(loan)
        table.insert(items, {
            text = prefix .. Loans.title(loan)
                .. (authors ~= "" and (" – " .. authors) or ""),
            keep_menu_open = true,
            callback = function(menu) showLoanDetails(menu, loan) end,
        })
    end
    return items
end

fetchLoans = function(menu)
    runTask(_("Retrieving your BorrowBox loans…"), function()
        local Session = require("borrowbox.session")
        local Loans = require("borrowbox.loans")
        local Covers = require("borrowbox.covers")
        local loans, err = Session.run(function(client)
            local list, list_err = Loans.getActiveLoans(client)
            if list then
                for _i, loan in ipairs(list) do
                    pcall(Covers.fetch, client, loan)
                end
            end
            return list, list_err
        end)
        if not loans then
            return { ok = false, error = err, signin_required = err == "signin_required" }
        end
        Session.saveCachedLoans(loans)
        local Expiry = require("borrowbox.expiry")
        Expiry.record(loans)
        pcall(Expiry.prune, loans)
        pcall(Covers.prune, loans)
        return { ok = true }
    end, function(result)
        if not result.ok then
            if result.signin_required then
                signIn(function() fetchLoans(menu) end, signInReason())
                return
            end
            showError(_("Could not retrieve loans:\n") .. tostring(result.error))
            return
        end
        Settings.deleteExpiredBooks()
        refreshLoansPage(menu)
    end)
end

---------------------------------------------------------------------------
-- Account
---------------------------------------------------------------------------

function Settings:getAccountItems()
    local Session = require("borrowbox.session")
    return {
        {
            text_func = function()
                return Session.hasCredentials() and _("Signed in – view details") or _("Not signed in")
            end,
            enabled_func = function() return Session.hasCredentials() end,
            keep_menu_open = true,
            callback = function()
                local creds = Session.loadCredentials()
                if not creds then return end
                local saved = Session.load()
                local status
                if saved and type(saved.expires_at) == "number" and saved.expires_at > os.time() then
                    status = _("active until ") .. os.date("%H:%M, %d %b", saved.expires_at)
                else
                    status = _("expired, renews automatically when needed")
                end
                UIManager:show(InfoMessage:new{
                    text = _("Library: ") .. tostring(creds.library_url):gsub("^https://", "")
                        .. "\n" .. _("Card number / username: ") .. creds.username
                        .. "\n" .. _("Session: ") .. status,
                })
            end,
        },
        {
            text_func = function()
                return Session.hasCredentials() and _("Sign in with a different account") or _("Sign in")
            end,
            keep_menu_open = true,
            callback = function(touchmenu)
                signIn(function()
                    touchmenu:updateItems()
                    UIManager:show(InfoMessage:new{ text = _("Signed in to BorrowBox."), timeout = 2 })
                end)
            end,
        },
        {
            text = _("Sign out"),
            help_text = _("Forgets your saved card number, PIN, session and loan list on this device. Downloaded books and the Adobe activation are kept."),
            keep_menu_open = true,
            enabled_func = function() return Session.hasCredentials() end,
            callback = function(touchmenu)
                Session.signOut()
                touchmenu:updateItems()
            end,
        },
    }
end

---------------------------------------------------------------------------
-- Advanced: troubleshooting and Adobe activation
---------------------------------------------------------------------------

local function crashLogPath()
    return require("datastorage"):getDataDir() .. "/crash.log"
end

-- Same switch as KOReader's Help > Report a bug > Enable verbose logging.
local function toggleVerboseLogging()
    local dbg = require("dbg")
    local Notification = require("ui/widget/notification")
    if G_reader_settings:isTrue("debug_verbose") then
        dbg:setVerbose(false)
        dbg:turnOff()
        G_reader_settings:makeFalse("debug_verbose")
        G_reader_settings:makeFalse("debug")
        Notification:notify(_("Verbose logging disabled"), Notification.SOURCE_ALWAYS_SHOW)
    else
        dbg:turnOn()
        dbg:setVerbose(true)
        G_reader_settings:makeTrue("debug")
        G_reader_settings:makeTrue("debug_verbose")
        Notification:notify(_("Verbose logging enabled"), Notification.SOURCE_ALWAYS_SHOW)
    end
    UIManager:askForRestart()
end

local TROUBLESHOOT_HELP = _([[Checks that BorrowBox is installed correctly, can save its settings, can reach your library and can sign in. The results are shown on screen and written to KOReader's log file, crash.log, in the KOReader folder.

To get help with a problem:
1. Open Troubleshooting and tap "Enable verbose logging", then restart KOReader when asked.
2. Do whatever went wrong again (for example, download the book).
3. Open Troubleshooting again.
4. Copy crash.log from the KOReader folder (connect the device to a computer) and send it with a short description of the problem.
5. Afterwards, open Troubleshooting and tap "Disable verbose logging".

Your card number, PIN, session and Adobe activation are never written to the log.]])

local function showTroubleshootingResult(lines, all_ok)
    local logger = require("logger")
    for _i, line in ipairs(lines) do
        logger.info("[BorrowBox] Troubleshooting:", line)
    end
    local verbose = G_reader_settings:isTrue("debug_verbose")
    local text = (all_ok and _("Everything looks OK.") or _("Some checks failed.")) .. "\n\n"
        .. table.concat(lines, "\n") .. "\n\n"
        .. _("These results have been written to KOReader's log:") .. "\n" .. crashLogPath() .. "\n\n"
        .. (verbose
            and _("Verbose logging is on. Repeat what went wrong, then send crash.log with a short description. Turn verbose logging off afterwards.")
            or _("To report a problem, tap \"How to get help\" for the steps."))
    UIManager:show(ConfirmBox:new{
        text = text,
        icon = all_ok and "notice-info" or "notice-warning",
        no_ok_button = true,
        cancel_text = _("Close"),
        other_buttons_first = true,
        other_buttons = {{
            {
                text = verbose and _("Disable verbose logging") or _("Enable verbose logging"),
                callback = toggleVerboseLogging,
            },
            {
                text = _("How to get help"),
                callback = function()
                    UIManager:show(InfoMessage:new{ text = TROUBLESHOOT_HELP })
                end,
            },
        }},
    })
end

function Settings.runTroubleshooting()
    local Troubleshoot = require("borrowbox.troubleshoot")
    local lines, all_ok = {}, true
    local function add(ok, label, detail)
        if ok == false then all_ok = false end
        local status = ok == nil and _("skipped") or (ok and _("OK") or _("problem"))
        table.insert(lines, "• " .. label .. ": " .. status .. (detail and detail ~= "" and (" – " .. detail) or ""))
    end

    local facts = Troubleshoot.facts()
    local install_ok, problems = Troubleshoot.checkInstall()
    add(install_ok, _("Plugin files"), table.concat(problems, "; "))
    local storage_ok, storage_err = Troubleshoot.checkStorage()
    add(storage_ok, _("Settings folder"), storage_err)
    add(facts.books_folder == "ok", _("Books folder"), facts.books_folder ~= "ok" and _("folder not found") or nil)

    local function finish(net)
        if net then
            add(net.connection_ok, _("Connection to library"), net.connection_ok == false and net.connection
                or (net.connection_ok == nil and net.connection) or nil)
            if net.signin_ok ~= nil then
                add(net.signin_ok, _("Sign-in"), not net.signin_ok and net.signin or nil)
            end
        end
        table.insert(lines, "")
        table.insert(lines, _("Plugin version: ") .. tostring(facts.plugin_version))
        table.insert(lines, _("KOReader: ") .. tostring(require("version"):getCurrentRevision()))
        table.insert(lines, _("Device: ") .. tostring(require("device"):info()))
        table.insert(lines, _("Library: ") .. facts.library .. " (" .. _("signed in: ") .. facts.signed_in .. ")")
        table.insert(lines, _("Adobe activation: ") .. facts.adobe_activation)
        showTroubleshootingResult(lines, all_ok)
    end

    if facts.signed_in ~= "yes" then
        add(nil, _("Connection to library"), _("sign in first"))
        finish(nil)
        return
    end
    runTask(_("Checking connection to BorrowBox…"), function()
        return Troubleshoot.checkNetwork()
    end, finish)
end

function Settings:getAdvancedItems()
    local Activation = require("borrowbox.activation")
    local items = {
        {
            text_func = function()
                return Activation.exists()
                    and _("Adobe activation: set up")
                    or _("Adobe activation: not set up yet")
            end,
            keep_menu_open = true,
            callback = function()
                UIManager:show(InfoMessage:new{
                    text = _("Library eBooks are protected with Adobe DRM. BorrowBox creates an anonymous Adobe activation for this device the first time you download a book. No Adobe account is needed.\n\nThe activation is only used for downloading. Books already on the device do not need it.\n\nAdobe ties each loan to the activation that first downloaded it, so back it up if you may need to download current loans again (for example after a reset)."),
                })
            end,
        },
        {
            text = _("Back up activation"),
            help_text = _("Save a copy of the activation to a folder. Keep it somewhere safe: current loans can only be downloaded again with the activation that first downloaded them."),
            enabled_func = function() return Activation.exists() end,
            keep_menu_open = true,
            callback = function()
                UIManager:show(PathChooser:new{
                    title = _("Choose a folder for the backup"),
                    path = preferences.getDirectoryStartPath("books"),
                    select_directory = true,
                    select_file = false,
                    show_files = false,
                    onConfirm = function(directory)
                        local path, err = Activation.backup(directory)
                        showError(path and (_("Activation backed up to:\n") .. path)
                            or (_("Backup failed: ") .. tostring(err)))
                    end,
                })
            end,
        },
        {
            text = _("Restore activation from backup"),
            help_text = _("Load an activation backup file created with 'Back up activation'."),
            keep_menu_open = true,
            callback = function(touchmenu)
                UIManager:show(PathChooser:new{
                    title = _("Choose an activation backup"),
                    path = preferences.getDirectoryStartPath("books"),
                    select_directory = false,
                    select_file = true,
                    file_filter = function(name) return name:match("%.json$") ~= nil end,
                    onConfirm = function(path)
                        local function doRestore()
                            local ok, err = Activation.restore(path)
                            showError(ok and _("Activation restored.")
                                or (_("Restore failed: ") .. tostring(err)))
                            touchmenu:updateItems()
                        end
                        if Activation.exists() then
                            UIManager:show(ConfirmBox:new{
                                text = _("Replace the current activation with this backup?"),
                                ok_text = _("Replace"),
                                ok_callback = doRestore,
                            })
                        else
                            doRestore()
                        end
                    end,
                })
            end,
            separator = true,
        },
        {
            text = _("Troubleshooting"),
            help_text = TROUBLESHOOT_HELP,
            keep_menu_open = true,
            callback = function() Settings.runTroubleshooting() end,
        },
    }
    return items
end

function Settings:getMenuItems()
    return {
        {
            text = _("My loans"),
            sub_item_table_func = function() return buildLoanItems() end,
        },
        {
            text = _("Account"),
            sub_item_table_func = function() return self:getAccountItems() end,
        },
        {
            text = _("Download options"),
            sub_item_table_func = function() return self:getDownloadItems() end,
        },
        {
            text = _("Advanced"),
            sub_item_table_func = function() return self:getAdvancedItems() end,
        },
    }
end

return Settings
