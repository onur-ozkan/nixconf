local M = {}
local group = vim.api.nvim_create_augroup('SidebarSelection', { clear = true })

function M.select(buf, namespace, row)
    if not row then return end
    vim.api.nvim_buf_set_extmark(buf, namespace, row - 1, 0, {
        end_row = row, end_col = 0, hl_group = 'SidebarSelection', hl_eol = true,
        priority = vim.hl.priorities.user + 1, -- NvimTree renders filenames at user priority.
    })
end

local function apply()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local ft = vim.bo[vim.api.nvim_win_get_buf(win)].filetype
        if ft == 'gitstatus' or ft == 'NvimTree' or (ft == 'githistory' and vim.w[win].history_pane == 'commits') then
            vim.wo[win].cursorlineopt = 'both'
            if ft ~= 'githistory' then vim.wo[win].cursorline = win == vim.api.nvim_get_current_win() end
        elseif vim.bo[vim.api.nvim_win_get_buf(win)].buftype == '' or ft == 'gitcommitview'
            or (ft == 'githistory' and vim.w[win].history_pane == 'diff') then
            vim.wo[win].cursorline = false
            if vim.bo[vim.api.nvim_win_get_buf(win)].buftype == '' and
                (vim.wo[win].winhighlight:find('NvimTree', 1, true) or vim.wo[win].winhighlight:find('SidebarSelection', 1, true)) then
                vim.wo[win].winhighlight, vim.wo[win].winfixwidth = '', false
            end
        end
    end
end

local function highlights()
    vim.api.nvim_set_hl(0, 'GitError', { fg = '#d75f5f', ctermfg = 1 })
    vim.api.nvim_set_hl(0, 'SidebarSelection', { bg = '#a293cb', fg = '#212121', ctermbg = 5, ctermfg = 0 })
    vim.api.nvim_set_hl(0, 'SidebarHover', { bg = '#353535', ctermbg = 236 })
    -- Keep replacement lines green and their old text red.
    for name, link in pairs({ MiniDiffOverChange = 'DiffDelete', MiniDiffOverContext = 'DiffDelete',
        MiniDiffOverChangeBuf = 'DiffAdd', MiniDiffOverContextBuf = 'DiffAdd' }) do
        vim.api.nvim_set_hl(0, name, { link = link })
    end
    vim.api.nvim_set_hl(0, 'NvimTreeCursorLine', { link = 'SidebarHover' })
    apply()
end

highlights()
vim.api.nvim_create_autocmd('ColorScheme', { group = group, callback = highlights })
vim.api.nvim_create_autocmd({ 'FileType', 'BufWinEnter', 'WinEnter' }, {
    group = group,
    callback = function()
        vim.schedule(apply)
    end,
})

vim.api.nvim_create_autocmd('FileType', {
    group = group,
    pattern = { 'gitstatus', 'NvimTree' },
    callback = function(event)
        for _, key in ipairs({ 'h', 'l', '<Left>', '<Right>' }) do
            vim.keymap.set({ 'n', 'x' }, key, '<Nop>', { buffer = event.buf, nowait = true })
        end
        vim.api.nvim_create_autocmd('CursorMoved', {
            group = group,
            buffer = event.buf,
            callback = function()
                local row, column = unpack(vim.api.nvim_win_get_cursor(0))
                if column ~= 0 then vim.api.nvim_win_set_cursor(0, { row, 0 }) end
            end,
        })
    end,
})

return M
