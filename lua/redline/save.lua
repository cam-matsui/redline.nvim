local M = {}

function M.read(path)
    local fd, err = vim.uv.fs_open(path, 'r', 0)
    if not fd then
        return nil, err
    end
    local stat = vim.uv.fs_fstat(fd)
    if not stat or stat.type ~= 'file' or stat.size > 1024 * 1024 then
        vim.uv.fs_close(fd)
        return nil, 'File exceeds the suggestion size limit or is not a regular file'
    end
    local bytes, e = vim.uv.fs_read(fd, stat.size, 0)
    vim.uv.fs_close(fd)
    return bytes, e
end

function M.decode(bytes)
    if bytes:find('\0', 1, true) or bytes:sub(1, 3) == '\239\187\191' then
        return nil
    end
    if bytes == '' then
        return {}, 'empty'
    end
    local crlf = bytes:find('\r\n', 1, true)
    local normalized = bytes:gsub('\r\n', '\n')
    if normalized:find('\r', 1, true) then
        return nil
    end
    local eol = normalized:sub(-1) == '\n'
    if eol then
        normalized = normalized:sub(1, -2)
    end
    local style = (crlf and 'crlf' or 'lf') .. (eol and ':eol' or ':noeol')
    local lines = vim.split(normalized, '\n', { plain = true })
    if #lines > 15000 then
        return nil
    end
    return lines, style
end

function M.observe(s, buf, event_path)
    if not s.root or not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= '' then
        return
    end
    local name = vim.api.nvim_buf_get_name(buf)
    local native = require('redline.native')
    local path = native.relative(s.root, name)
    if not path then
        return
    end
    -- :write other/path and partial file writes are not writes of this file.
    if event_path and event_path ~= '' then
        local written = vim.fn.fnamemodify(event_path, ':p')
        if
            vim.fs.normalize(written) ~= vim.fs.normalize(name)
            and vim.uv.fs_realpath(written) ~= vim.uv.fs_realpath(name)
        then
            return
        end
    end
    if not s.pr then
        require('redline.session').reload_files(s)
        return
    end
    local abs = native.regular(s.root, path)
    if not abs then
        return
    end
    if not s.pr.patches[path] then
        local known = false
        for _, entry in ipairs(s.files) do
            if entry.path == path then
                known = true
                break
            end
        end
        if not known then
            s.files[#s.files + 1] = { path = path, status = 'M', additions = 0, deletions = 0, reviewer_only = true }
        end
        require('redline.sync').capture(s, path, nil, 'Not a verified PR patch')
        return
    end
    local bytes, err = M.read(abs)
    if bytes and not M.decode(bytes) then
        bytes, err = nil, 'Unsupported text encoding or file size'
    end
    require('redline.sync').capture(s, path, bytes, err)
end

-- A formatter can rewrite the file after BufWritePost. Never turn the new
-- contents into feedback by reading them during a retry or submission.
function M.changed(s)
    if not s.root or not s.writer then
        return
    end
    local native = require('redline.native')
    for path, digest in pairs(s.writer.data.fingerprints or {}) do
        local abs = native.regular(s.root, path)
        local current = abs and M.read(abs)
        if not current or vim.fn.sha256(current) ~= digest then
            return path .. ' changed on disk after the last save; inspect and save again before submitting'
        end
    end
end

function M.compile(pr, path, bytes, cb)
    local saved, style = M.decode(bytes)
    if not saved then
        cb(nil, 'Unsupported text encoding or file size')
        return
    end
    if not pr.patches[path] then
        cb(nil, 'Not a verified PR patch')
        return
    end
    local git = require('redline.git')
    git.raw({ '--literal-pathspecs', 'ls-tree', '-z', pr.head_oid, '--', path }, { cwd = pr.workspace }, function(tree)
        if tree.code ~= 0 or not tree.stdout:match('^100[67][0-7][0-7] blob ') then
            cb(nil, 'Not a regular text file at PR HEAD')
            return
        end
        git.raw({ 'show', pr.head_oid .. ':' .. path }, { cwd = pr.workspace, timeout = 10000 }, function(out)
            local head, original_style
            if out.code == 0 then
                head, original_style = M.decode(out.stdout)
            end
            if not head then
                cb(nil, 'Cannot read the pinned text file')
                return
            end
            if style ~= original_style and style ~= 'empty' and original_style ~= 'empty' then
                cb(nil, 'Line-ending changes cannot be expressed as suggestions')
                return
            end
            cb(require('redline.suggestions').compile(path, head, saved, pr.patches[path]))
        end)
    end)
end

return M
