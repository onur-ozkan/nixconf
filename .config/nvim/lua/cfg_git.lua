local M = {}
local git_files = require 'git_files'
local icons = require 'git_icons'
local revert = require 'git_revert'
local layout = require 'sidebar_layout'
local summary = require 'git_summary'
local review = require 'git_review'
local style = require 'sidebar_style'
local git = git_files.run
local sections = { 'staged', 'unstaged' }
local panels, opening = {}, {}
local namespace = vim.api.nvim_create_namespace('GitChanges')
local selection_namespace = vim.api.nvim_create_namespace('GitSelection')
local group = vim.api.nvim_create_augroup('GitChanges', { clear = true })
local timer, refresh_scheduled
local update_selection, follow_editor, selection_pending
local function schedule_selection()
    if selection_pending then return end
    selection_pending = true
    vim.schedule(function() selection_pending = false; update_selection() end)
end
local function notify(output)
    git_files.error('Git: ' .. vim.trim(output.stderr))
end

local function in_visual_mode()
    local mode = vim.fn.mode():sub(1, 1)
    return mode == 'v' or mode == 'V' or mode == '\22'
end

local function selection_range()
    local first, last = vim.fn.line('.'), vim.fn.line('.')
    if in_visual_mode() then
        first = vim.fn.line('v')
        vim.cmd('normal! ' .. vim.keycode('<Esc>'))
    end
    return math.min(first, last), math.max(first, last)
end

local function selected(panel)
    if not vim.api.nvim_win_is_valid(panel.win) then return end
    return panel.rows[vim.api.nvim_win_get_cursor(panel.win)[1]]
end

local function file_entry(row)
    if row and row.section and not row.children then return row end
end

local function path_key(section, path, directory)
    return section .. '\0' .. path .. (directory and '\0' or '')
end

local function row_key(row)
    if row then return row.directory or path_key(row.section, row.path, row.children) end
end

local function focused_row(panel, rows, reviewed)
    local path = panel.focus_path
    if panel.focus_root == panel.root and path then
        if reviewed and reviewed.root == panel.root and reviewed.path == path then
            local row = rows[row_key(reviewed)]
            if row then return row end
        end
        return rows[path_key('unstaged', path)] or rows[path_key('staged', path)]
    end
end

update_selection = function()
    local win, tab = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_tabpage()
    local panel = panels[tab]
    if panel then follow_editor(panel, win) end
    local active = review.current()
    for owner, panel in pairs(panels) do
        if vim.api.nvim_win_is_valid(panel.win) and vim.api.nvim_buf_is_valid(panel.buf) then
            vim.api.nvim_buf_clear_namespace(panel.buf, selection_namespace, 0, -1)
            if owner == tab then
                local rows = panel.row_by_key
                local reviewed = active or panel.focus_review
                if not review.valid(reviewed) then reviewed = nil end
                style.select(panel.buf, selection_namespace, focused_row(panel, rows, reviewed))
            end
        end
    end
    require('cfg_nvimtree').review(active)
end

local function folders_first(a, b)
    if (a.children ~= nil) ~= (b.children ~= nil) then return a.children ~= nil end
    if a.sort_name == b.sort_name then return a.name < b.name end
    return a.sort_name < b.sort_name
end

local function parent_path(path)
    return path:match('^(.+)/[^/]+/?$') or ''
end

local function build_trees(changes, collapsed, preferred, reveal)
    local trees = { staged = { children = {} }, unstaged = { children = {} } }
    local folders = {}
    local function unfold(section, path)
        while path ~= '' do
            collapsed[path_key(section, path, true)] = nil
            path = parent_path(path)
        end
    end
    local function children(section, path)
        if path == '' then return trees[section].children end
        local key = path_key(section, path, true)
        if folders[key] then return folders[key].children end
        local name = path:match('[^/]+$')
        local node = { section = section, path = path, name = name, sort_name = name:lower(), children = {} }
        folders[key] = node
        local parent = parent_path(path)
        table.insert(children(section, parent), node)
        if key == preferred then unfold(section, parent) end
        return node.children
    end
    local function add(section, change, status)
        local path, name = parent_path(change.path), change.path:match('([^/]+)/?$')
        table.insert(children(section, path), { section = section, status = status, path = change.path,
            old_path = change.old_path, conflict = change.conflict, submodule = change.submodule, rename = status == 'R',
            name = name, sort_name = name:lower() })
        if change.path == reveal or path_key(section, change.path) == preferred then unfold(section, path) end
    end
    for _, change in ipairs(changes) do
        local x, y = change.x, change.y
        if change.conflict then x, y = ' ', 'U' end
        if x ~= ' ' and x ~= '?' then add('staged', change, x) end
        if y ~= ' ' then add('unstaged', change, y) end
    end
    local function sort(node)
        table.sort(node.children, folders_first)
        node.count = #node.children
        for _, child in ipairs(node.children) do
            if child.children then node.count = node.count + sort(child) - 1 end
        end
        return node.count
    end
    for _, root in pairs(trees) do sort(root) end
    return trees
end

local function containing_repository(repositories, path)
    if repositories[path] then return repositories[path] end
    for dir in vim.fs.parents(path) do
        if repositories[dir] then return repositories[dir] end
    end
    return repositories['/']
end

local function build_repositories(base, roots)
    local directories, repositories = {}, {}
    local function directory(path)
        if directories[path] then return directories[path] end
        local name = vim.fs.basename(path)
        local node = { directory = path, name = name ~= '' and name or path }
        directories[path] = node
        if path ~= base then
            local parent = directory(vim.fs.dirname(path))
            node.parent = parent
            parent.children = parent.children or {}
            table.insert(parent.children, node)
        end
        return node
    end
    for _, root in ipairs(roots) do
        local node = directory(root)
        node.repository = root
        repositories[root] = node
    end
    return repositories, { directories[base] }
end

local function render(panel, preferred, reveal)
    summary.close()
    local cursor = vim.api.nvim_win_get_cursor(panel.win)[1]
    local current = panel.rows[cursor]
    local lines, rows, row_by_key, highlights = {}, {}, {}, {}
    local renderer = panel.renderer
    local arrows = renderer.icons.show.folder_arrow and renderer.icons.glyphs.folder
    local arrow_pad = arrows and renderer.icons.padding.folder_arrow or ''
    local file_pad = arrows and (' ' .. arrow_pad) or ''
    local function highlight(column, text, group)
        if text ~= '' then highlights[#highlights + 1] = { #lines - 1, column, column + #text, group } end
    end
    local function draw(nodes, depth)
        local indent = string.rep(' ', depth * renderer.indent_width)
        for _, node in ipairs(nodes) do
            local key = row_key(node)
            local name = vim.fn.strtrans(node.name)
            local open, arrow
            if node.children then
                local collapsed = node.directory and panel.repo_collapsed or panel.collapsed
                open = not collapsed[key]
                arrow = arrows and (open and arrows.arrow_open or arrows.arrow_closed) or ''
            end
            local prefix = indent .. (arrow and arrow .. arrow_pad or file_pad)
            if node.repository then
                local icon = panel.dirty[key] and icons.M .. ' ' or ''
                lines[#lines + 1] = prefix .. icon .. name
                highlight(#prefix, icon, 'NvimTreeGitDirty')
            elseif node.children then
                local suffix = node.count and (' (' .. node.count .. ')') or '/'
                lines[#lines + 1] = prefix .. name .. suffix
                highlight(#prefix, name, open and 'NvimTreeOpenedFolderName' or 'NvimTreeFolderName')
                highlight(#prefix + #name, suffix, 'Comment')
            else
                prefix = prefix .. (icons[node.status] or node.status) .. ' '
                local from = node.rename and node.old_path and ' <- ' .. vim.fn.strtrans(node.old_path) or ''
                lines[#lines + 1] = prefix .. name .. (node.submodule and ' [submodule]' or '') .. from
                if vim.tbl_contains(renderer.special_files, node.name) then
                    highlight(#prefix, name, 'NvimTreeSpecialFile')
                end
            end
            if arrow then highlight(#indent, arrow, open and 'NvimTreeFolderArrowOpen' or 'NvimTreeFolderArrowClosed') end
            rows[#lines], row_by_key[key] = node, #lines
            if open then draw(node.children, depth + 1) end
        end
    end
    lines[1] = 'Repositories'
    highlight(0, lines[1], 'Title')
    draw(panel.repo_tree, 0)
    lines[#lines + 1] = ''
    if not panel.trees then lines[#lines + 1] = 'Loading Git changes...' end
    for _, section in ipairs(panel.trees and sections or {}) do
        local tree = panel.trees[section]
        local title = section == 'staged' and 'Staged Changes' or 'Unstaged Changes'
        lines[#lines + 1] = title .. ' (' .. tree.count .. ')'
        highlight(0, lines[#lines], 'Title')
        if tree.count == 0 then
            lines[#lines + 1] = '  (none)'
        else
            draw(tree.children, 0)
        end
        lines[#lines + 1] = ''
    end
    local target = row_by_key[preferred]
        or (reveal and (focused_row(panel, row_by_key, panel.focus_review) or row_by_key[panel.root]))
        or row_by_key[row_key(current)]
    if current and current.section and not target then
        local path = parent_path(current.path)
        while path ~= '' and not target do
            target = row_by_key[path_key(current.section, path, true)]
            path = parent_path(path)
        end
    end
    panel.rows, panel.row_by_key = rows, row_by_key
    vim.api.nvim_buf_clear_namespace(panel.buf, namespace, 0, -1)
    vim.bo[panel.buf].modifiable = true
    vim.api.nvim_buf_set_lines(panel.buf, 0, -1, false, lines)
    vim.bo[panel.buf].modifiable = false
    for _, mark in ipairs(highlights) do
        vim.api.nvim_buf_set_extmark(panel.buf, namespace, mark[1], mark[2], {
            end_col = mark[3], hl_group = mark[4], priority = vim.hl.priorities.syntax,
        })
    end
    style.select(panel.buf, namespace, row_by_key[panel.root])
    vim.api.nvim_win_set_cursor(panel.win, { target or math.min(cursor, #lines), 0 })
    schedule_selection()
end

local function can_render(panel)
    return panels[panel.tab] == panel and not panel.mutating
        and (vim.api.nvim_get_current_win() ~= panel.win or not in_visual_mode())
end

local function refresh_panel(panel, status)
    if not status or not status.full or not can_render(panel) then return end
    if status.error then
        if panel.error ~= status.error.stderr then notify(status.error) end
        panel.error = status.error.stderr
        return
    end
    panel.error = nil
    local preferred, reveal = panel.preferred, panel.reveal
    if panel.raw == status.raw and not preferred and not reveal then return end
    local row = selected(panel)
    reveal = reveal and (reveal == 'opening' or vim.api.nvim_get_current_win() ~= panel.win
        or (row and row.repository == panel.root))
    local changes = status.changes or git_files.changes(status.raw)
    panel.trees = build_trees(changes, panel.collapsed, preferred, reveal and panel.focus_path)
    panel.raw, panel.preferred, panel.reveal = status.raw, nil, nil
    panel.dirty[panel.root] = status.raw ~= ''
    render(panel, preferred, reveal)
end

-- Check inactive repositories one at a time, outside the active status queue.
local function refresh_dirty(panel)
    if vim.uv.now() < (panel.dirty_at or 0) or not can_render(panel) then return end
    panel.dirty_at = math.huge
    local dirty = {}
    local function scan(previous)
        if not can_render(panel) or panel.tab ~= vim.api.nvim_get_current_tabpage() then
            panel.dirty_at = nil
            return
        end
        local root = next(panel.repositories, previous)
        if root == panel.root then root = next(panel.repositories, root) end
        if root then
            git(root, { 'status', '--porcelain=v2', '-z', '--untracked-files=normal' }, function(output)
                if output.code == 0 then dirty[root] = output.stdout ~= '' end
                scan(root)
            end)
            return
        end
        panel.dirty_at = vim.uv.now() + 6000
        local changed
        for repo, value in pairs(dirty) do
            if repo ~= panel.root and value ~= (panel.dirty[repo] or false) then
                panel.dirty[repo], changed = value, true
            end
        end
        if changed then render(panel) end
    end
    scan()
end

local function refresh_visible()
    local tab = vim.api.nvim_get_current_tabpage()
    local panel = panels[tab]
    local root = panel and not panel.mutating and panel.root
    git_files.refresh(root and { [root] = true }, function(data)
        if not root or panel.root ~= root then return end
        refresh_panel(panel, data[root])
        if tab == vim.api.nvim_get_current_tabpage() then refresh_dirty(panel) end
    end)
    review.refresh()
end

local function schedule_refresh()
    if refresh_scheduled then return end
    refresh_scheduled = true
    vim.defer_fn(function()
        refresh_scheduled = false
        refresh_visible()
    end, 100)
end

local function show_repository(panel, root)
    panel.root, panel.collapsed, panel.trees = root, {}, nil
    panel.raw, panel.error, panel.preferred = nil, nil, nil
    render(panel, root)
    refresh_visible()
end

local function editor_file(win)
    if not layout.is_editor(win) then return end
    local path = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
    if path ~= '' and not path:match('^%a[%w+.-]*://') and vim.fn.isdirectory(path) == 0 then return path end
end

local function expand_ancestors(panel, repo)
    local parent = repo.parent
    while parent do
        panel.repo_collapsed[parent.directory] = nil
        parent = parent.parent
    end
end

local function focus_file(panel, path, reviewed)
    panel.editor_path, panel.focus_root, panel.focus_path, panel.reveal = path, nil, nil, nil
    panel.focus_review = reviewed
    if not path then return end
    local dir = git_files.directory(path)
    path = vim.fs.joinpath(vim.uv.fs_realpath(dir) or dir, vim.fs.relpath(dir, path))
    local repo = containing_repository(panel.repositories, path)
    if not repo then return end
    panel.focus_root, panel.focus_path = repo.repository, vim.fs.relpath(repo.repository, path)
    panel.reveal = true
    expand_ancestors(panel, repo)
    return repo.repository
end

follow_editor = function(panel, win)
    if panel.mutating or not layout.is_editor(win) then return end
    local path = editor_file(win)
    panel.editor = win
    if path == panel.editor_path then panel.focus_review = review.current(); return end
    local root = focus_file(panel, path, review.current())
    if not root then return end
    if root == panel.root then schedule_refresh() else show_repository(panel, root) end
end

local function toggle_fold(panel, entry)
    if not entry or not entry.children then return end
    local folds, key = entry.directory and panel.repo_collapsed or panel.collapsed, row_key(entry)
    folds[key] = not folds[key] or nil
    render(panel)
end

local function open_repository(panel, entry)
    if panel.mutating then return end
    if entry.repository == panel.root then toggle_fold(panel, entry); return end
    expand_ancestors(panel, entry)
    panel.repo_collapsed[entry.repository] = nil
    panel.editor_path, panel.reveal = nil, nil
    show_repository(panel, entry.repository)
end

local function open_entry(panel, preview)
    local entry = selected(panel)
    if not entry then return end
    if preview and (entry.repository or entry.children or entry.submodule) then return end
    if entry.repository then
        open_repository(panel, entry)
        return
    end
    if entry.children then
        toggle_fold(panel, entry)
        return
    end
    if entry.submodule then
        local repo = panel.repositories[vim.fs.joinpath(panel.root, entry.path)]
        if repo then open_repository(panel, repo)
        else git_files.error('Submodule checkout unavailable: ' .. vim.fn.strtrans(entry.path)) end
        return
    end
    if entry.path:sub(-1) == '/' then return end -- Git lists untracked embedded repositories as directories.
    summary.close()
    require('cfg_history').restore(panel.tab)
    local win = layout.editor(panel.tab, panel.editor)
    if not win then
        vim.api.nvim_set_current_win(panel.win)
        vim.cmd 'rightbelow vnew'
        win = vim.api.nvim_get_current_win()
    end
    panel.editor = win
    review.open(panel.root, entry, win)
    if preview and vim.api.nvim_win_is_valid(panel.win) then vim.api.nvim_set_current_win(panel.win) end
    schedule_selection()
end

local function toggle_stage(panel)
    local entry = selected(panel)
    if not entry or not entry.section or panel.mutating then return end
    local paths = {}
    local function collect(row)
        if row.children then
            for _, child in ipairs(row.children) do collect(child) end
        elseif not (row.submodule and row.section == 'unstaged' and row.status == 'M' and row.submodule:sub(2, 2) ~= 'C') then
            paths[#paths + 1] = row.path
            if row.rename then paths[#paths + 1] = row.old_path end
        end
    end
    collect(entry)
    if #paths == 0 then
        git_files.error('Select the submodule under Repositories to stage its files')
        return
    end
    summary.close()
    panel.mutating = true
    git_files.invalidate(panel.root)
    local args = entry.section == 'staged' and { 'reset', '--quiet' } or { 'add' }
    vim.list_extend(args, { '--pathspec-from-file=-', '--pathspec-file-nul' })
    git(panel.root, args, function(output)
        panel.mutating = false
        git_files.invalidate(panel.root)
        if output.code ~= 0 then
            notify(output)
        else
            local destination = entry.section == 'staged' and 'unstaged' or 'staged'
            panel.preferred = path_key(destination, entry.path, entry.children)
        end
        schedule_selection()
        refresh_visible()
    end, { stdin = table.concat(paths, '\0') .. '\0' })
end

local function revert_files(panel)
    if panel.mutating then return end
    summary.close()
    local first, last = selection_range()
    local entries, seen = {}, {}
    for line = first, last do
        local entry = file_entry(panel.rows[line])
        if entry then
            if entry.section == 'staged' then
                git_files.error('Cannot revert staged changes')
                return
            end
            if not seen[entry.path] then table.insert(entries, entry); seen[entry.path] = true end
        end
    end
    if #entries == 0 then return end
    panel.mutating = true
    git_files.invalidate(panel.root)
    revert.files(panel.root, entries, function(err)
        panel.mutating = false
        git_files.invalidate(panel.root)
        if err then git_files.error(err) end
        schedule_selection()
        refresh_visible()
    end, function() return panels[panel.tab] == panel and vim.api.nvim_win_is_valid(panel.win) end)
end

local function close_panel(panel)
    summary.close()
    layout.prepare(panel.tab)
    panels[panel.tab] = nil
    local focused = vim.api.nvim_get_current_win() == panel.win
    if #vim.api.nvim_tabpage_list_wins(panel.tab) == 1 then
        -- Keep Backspace usable even after :q closed the last editor window.
        vim.api.nvim_win_set_buf(panel.win, vim.api.nvim_create_buf(true, false))
        for key, value in pairs(panel.win_options) do vim.wo[panel.win][key] = value end
    else
        vim.api.nvim_win_close(panel.win, true)
        local win = layout.editor(panel.tab, panel.editor)
        if focused and win then vim.api.nvim_set_current_win(win) end
    end
    layout.finish(panel.tab)
end

function M.toggle()
    local tab = vim.api.nvim_get_current_tabpage()
    if panels[tab] and vim.api.nvim_win_is_valid(panels[tab].win) then
        close_panel(panels[tab])
        return
    end
    if opening[tab] then opening[tab] = nil; return end
    local request = {}
    opening[tab] = request
    local editor = layout.editor(tab, vim.api.nvim_get_current_win())
    local reviewed = review.current()
    local path = editor_file(editor)
    local directory = vim.fn.getcwd()
    local buffer = editor and vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(editor))
    if buffer and vim.fn.isdirectory(buffer) == 1 then directory = buffer
    elseif path and not vim.fs.relpath(directory, path) then directory = git_files.directory(path) end
    directory = vim.uv.fs_realpath(directory) or directory
    git_files.repositories(directory, function(base, repositories, err)
        if opening[tab] ~= request then return end
        opening[tab] = nil
        if vim.api.nvim_get_current_tabpage() ~= tab then return end
        if err then notify(err) end
        if #repositories == 0 then
            if not err then vim.api.nvim_echo({ { 'No Git repositories found in ' .. directory, 'Comment' } }, false, {}) end
            return
        end
        local anchor = layout.prepare(tab, 'gitstatus', editor)
        if anchor then vim.api.nvim_set_current_win(anchor) end
        vim.cmd('topleft ' .. layout.width('gitstatus') .. 'vnew')
        local tree = require('nvim-tree.api').config.global()
        local nodes, repo_tree = build_repositories(base, repositories)
        local panel = {
            tab = tab, repositories = nodes, repo_tree = repo_tree, editor = editor,
            win = vim.api.nvim_get_current_win(), buf = vim.api.nvim_get_current_buf(),
            rows = {}, row_by_key = {}, collapsed = {}, repo_collapsed = {}, dirty = {}, win_options = {}, renderer = tree.renderer,
        }
        local enclosing = containing_repository(nodes, directory)
        panel.root = focus_file(panel, path, reviewed) or (enclosing and enclosing.repository) or repositories[1]
        panel.reveal = 'opening'
        panels[tab] = panel
        vim.w[panel.win].sidebar_width = 40
        vim.api.nvim_buf_set_name(panel.buf, 'git-changes://' .. tab .. '/' .. panel.root)
        for key, value in pairs({ buftype = 'nofile', bufhidden = 'wipe', buflisted = false,
            swapfile = false, undolevels = -1, filetype = 'gitstatus' }) do
            vim.bo[panel.buf][key] = value
        end
        for key, value in pairs({ number = tree.view.number, relativenumber = tree.view.relativenumber, wrap = false,
            signcolumn = tree.view.signcolumn, cursorline = true, winfixwidth = true, spell = false,
            foldenable = false, foldcolumn = '0', list = false, cursorlineopt = tree.view.cursorlineopt,
            winhighlight = table.concat({ 'Normal:NvimTreeNormal', 'NormalNC:NvimTreeNormalNC',
                'CursorLine:NvimTreeCursorLine', 'LineNr:NvimTreeLineNr', 'CursorLineNr:NvimTreeCursorLineNr',
                'SignColumn:NvimTreeSignColumn', 'EndOfBuffer:NvimTreeEndOfBuffer', 'WinSeparator:NvimTreeWinSeparator',
            }, ',') }) do
            panel.win_options[key] = vim.wo[panel.win][key]
            vim.wo[panel.win][key] = value
        end
        render(panel, panel.root)
        layout.finish(tab)
        vim.keymap.set('n', '<Esc>', function() close_panel(panel) end,
            { buffer = panel.buf, silent = true, desc = 'Close Git sidebar' })
        for _, key in ipairs({ '<CR>', '<2-LeftMouse>' }) do
            vim.keymap.set('n', key, function() open_entry(panel) end,
                { buffer = panel.buf, silent = true, desc = 'Open repository, folder, or file diff' })
        end
        vim.keymap.set('n', 'za', function() toggle_fold(panel, selected(panel)) end,
            { buffer = panel.buf, silent = true, desc = 'Toggle repository / folder fold' })
        vim.keymap.set('n', '<Tab>', function()
            local entry = file_entry(selected(panel))
            if entry then summary.open(panel.root, entry, panel.win) end
        end, { buffer = panel.buf, silent = true, desc = 'Diff summary (Tab / Ctrl+i)' })
        vim.keymap.set('n', '<C-p>', function() open_entry(panel, true) end,
            { buffer = panel.buf, silent = true, desc = 'Preview inline diff' })
        vim.keymap.set('n', '<Space>', function() toggle_stage(panel) end,
            { buffer = panel.buf, silent = true, desc = 'Stage / unstage file or folder' })
        vim.keymap.set({ 'n', 'x' }, 'X', function() revert_files(panel) end,
            { buffer = panel.buf, silent = true, desc = 'Revert current / selected files' })
        refresh_visible()
    end)
end

vim.api.nvim_create_autocmd({ 'BufEnter', 'BufWritePost', 'BufFilePost', 'DirChanged', 'FocusGained', 'TabEnter', 'WinEnter' }, {
    group = group,
    callback = schedule_refresh,
})

vim.api.nvim_create_autocmd({ 'WinEnter', 'BufEnter', 'BufFilePost', 'TabEnter', 'ColorScheme' }, {
    group = group, callback = schedule_selection,
})
vim.api.nvim_create_autocmd('User', { group = group, pattern = 'GitReviewChanged', callback = schedule_selection })

vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = function(event)
        for tab, panel in pairs(panels) do
            if panel.win == tonumber(event.match) then panels[tab] = nil end
        end
    end,
})

vim.api.nvim_create_autocmd('BufWipeout', {
    group = group,
    callback = function(event)
        for tab, panel in pairs(panels) do
            if panel.buf == event.buf then panels[tab] = nil end
        end
    end,
})

vim.api.nvim_create_autocmd('VimLeavePre', {
    group = group,
    callback = function()
        if timer then timer:stop(); timer:close(); timer = nil end
    end,
})

-- Refresh visible UI, including external Git/worktree changes.
timer = vim.uv.new_timer()
timer:start(1500, 1500, vim.schedule_wrap(refresh_visible))
schedule_refresh()

return M
