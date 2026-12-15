-- The editor owns the buffer. Redline only associates it with a review window.
local M = {}

function M.path(root, relative)
    if not root or not relative or relative == '' or relative:match('^[/\\]') or relative:find('\0', 1, true) then
        return nil
    end
    if vim.fn.has('win32') == 1 and (relative:find('\\', 1, true) or relative:match('^%a:')) then
        return nil
    end
    for part in relative:gmatch('[^/]+') do
        if part == '.' or part == '..' or part:lower() == '.git' then
            return nil
        end
    end
    local real = vim.uv.fs_realpath(root) or root
    local abs = vim.fs.joinpath(real, relative)
    local probe = abs
    repeat
        local stat = vim.uv.fs_lstat(probe)
        if stat then
            local target = vim.uv.fs_realpath(probe)
            if not target or (target ~= real and not vim.startswith(target, real .. '/')) then
                return nil
            end
            break
        end
        probe = vim.fs.dirname(probe)
    until not probe or probe == real
    return abs
end

function M.relative(root, name)
    if not root or name == '' then
        return nil
    end
    local real = vim.uv.fs_realpath(root) or root
    local normalized = vim.fs.normalize(name)
    for _, base in ipairs({ real, root }) do
        if vim.startswith(normalized, base .. '/') then
            local path = normalized:sub(#base + 2)
            if M.path(root, path) then
                return path
            end
        end
    end
end

function M.regular(root, path)
    local abs = M.path(root, path)
    if not abs then
        return nil
    end
    local actual = vim.uv.fs_realpath(abs)
    local stat = actual and vim.uv.fs_lstat(abs)
    -- A symlink (even one pointing inside the repository) does not identify
    -- the file GitHub thinks is being saved. Normal Neovim may still open it.
    if not stat or stat.type ~= 'file' or actual ~= abs then
        return nil
    end
    return abs
end

function M.open(win, root, path)
    local abs = M.path(root, path)
    if not abs or not vim.api.nvim_win_is_valid(win) then
        return nil
    end
    local ok, result = pcall(vim.api.nvim_win_call, win, function()
        local buf = vim.fn.bufnr(abs)
        if buf < 0 then
            buf = vim.fn.bufadd(abs)
        end
        if vim.bo[buf].buftype ~= '' then
            return nil
        end
        -- :buffer performs normal file loading on its first visit (including
        -- BufRead, filetype and BufEnter); :hide preserves modified buffers.
        vim.api.nvim_cmd({ cmd = 'buffer', args = { tostring(buf) }, mods = { hide = true } }, {})
        vim.bo[buf].buflisted = true
        return buf
    end)
    if not ok then
        vim.notify('redline: ' .. tostring(result), vim.log.levels.ERROR)
        return nil
    end
    return result
end

function M.associate(session, win, buf, path, side)
    session.views = session.views or {}
    session.views[win] = { buf = buf, path = path, side = side }
end

return M
