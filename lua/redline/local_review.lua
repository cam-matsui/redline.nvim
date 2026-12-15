-- Local discussions live outside the project. Store anchor hashes, not source
-- code. Never put restored feedback on a different line just because it exists.
local journal = require('redline.journal')
local M = {}

local function identity(s)
    local src = s.source
    return vim.fn.sha256(
        vim.json.encode({ vim.uv.fs_realpath(s.root) or s.root, src.kind, src.base_oid or '', src.head_oid or '' })
    )
end

local function digest(c, lines)
    if not lines or not c.line or c.line > #lines then
        return
    end
    return vim.fn.sha256(table.concat(lines, '\n', c.start_line or c.line, c.line))
end

function M.anchor(s, c)
    if s.shown and s.shown.entry.path == c.path then
        local buf = c.side == 'LEFT' and s.layout.left_buf or s.layout.right_buf
        if buf and vim.api.nvim_buf_is_valid(buf) then
            c.digest = digest(c, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
        end
    end
end

function M.attach(s)
    if s.pr then
        return
    end
    local path = vim.fs.joinpath(vim.fn.stdpath('state'), 'redline', 'local', identity(s) .. '.json')
    local saved, err = journal.read(path)
    if err or (saved and (type(saved.comments) ~= 'table' or type(saved.next_id) ~= 'number')) then
        vim.notify('redline: cannot restore discussions: ' .. path, vim.log.levels.WARN)
        return
    end
    s.local_path = path
    if not saved then
        return
    end
    s.comments, s.next_comment_id, s.local_revision = saved.comments, saved.next_id, saved.revision
    local present = {}
    for _, f in ipairs(s.files) do
        present[f.path] = true
    end
    for _, c in ipairs(s.comments) do
        if not present[c.path] then
            c.state = 'outdated'
        elseif c.line and c.side == 'RIGHT' then
            local abs = require('redline.native').regular(s.root, c.path)
            local buf = abs and vim.fn.bufnr(abs)
            local contents
            if buf and buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
                contents = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
            elseif abs then
                local ok, value = pcall(vim.fn.readfile, abs)
                if ok then
                    contents = value
                end
            end
            if not c.digest or digest(c, contents) ~= c.digest then
                c.state = 'outdated'
            end
        end
    end
end

function M.persist(s)
    if not s.local_path or s.closed then
        return
    end
    local current, err = journal.read(s.local_path)
    if err or (current and current.revision) ~= s.local_revision then
        vim.notify('redline: local discussions changed elsewhere; export before closing', vim.log.levels.WARN)
        return
    end
    local revision = (s.local_revision or 0) + 1
    local ok, problem = journal.write(
        s.local_path,
        { version = 1, revision = revision, comments = s.comments, next_id = s.next_comment_id }
    )
    if ok then
        s.local_revision = revision
    else
        vim.notify('redline: ' .. tostring(problem), vim.log.levels.WARN)
    end
end
return M
