local uv = vim.uv
local M = {}

function M.path(pr)
    local key = table.concat({ pr.host or 'github.com', pr.node_id or pr.url, pr.head_oid, pr.base_oid }, '\n')
    return vim.fs.joinpath(vim.fn.stdpath('state'), 'redline', 'pending', vim.fn.sha256(key) .. '.json')
end

function M.read(path)
    local stat = uv.fs_stat(path)
    if not stat then
        return nil
    end
    local ok, lines = pcall(vim.fn.readfile, path)
    if not ok then
        return nil, 'Could not read draft journal'
    end
    local decoded, data = pcall(vim.json.decode, table.concat(lines, '\n'))
    if not decoded or type(data) ~= 'table' or data.version ~= 1 then
        return nil, 'Invalid draft journal: ' .. path
    end
    return data
end

function M.write(path, data)
    local ok, serialized = pcall(vim.json.encode, data)
    if not ok then
        return nil, tostring(serialized)
    end
    vim.fn.mkdir(vim.fs.dirname(path), 'p', 448)
    local tmp = path .. '.' .. uv.os_getpid() .. '.' .. tostring(uv.hrtime()) .. '.tmp'
    local fd, err = uv.fs_open(tmp, 'wx', 384)
    if not fd then
        return nil, err
    end
    local bytes, write_err = uv.fs_write(fd, serialized, 0)
    uv.fs_close(fd)
    if bytes ~= #serialized then
        uv.fs_unlink(tmp)
        return nil, write_err or 'Short write'
    end
    local renamed, rename_err = uv.fs_rename(tmp, path)
    if not renamed then
        uv.fs_unlink(tmp)
        return nil, rename_err
    end
    return true
end

return M
