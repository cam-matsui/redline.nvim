local git = require('redline.git')
local native = require('redline.native')
local M = {}

local function tokens(raw)
    return vim.split(raw, '\0', { plain = true, trimempty = true })
end

function M.parse_files(status, stats, untracked)
    local fields, entries, by_path = tokens(status), {}, {}
    local function put(path, kind, old_path)
        if not path or by_path[path] then
            return
        end
        local entry = { path = path, status = kind, old_path = old_path, additions = 0, deletions = 0 }
        by_path[path] = entry
        table.insert(entries, entry)
    end
    local i = 1
    while fields[i] do
        local kind = fields[i]:sub(1, 1)
        if kind == 'R' or kind == 'C' then
            put(fields[i + 2], kind, fields[i + 1])
            i = i + 3
        else
            put(fields[i + 1], kind)
            i = i + 2
        end
    end
    fields, i = tokens(stats), 1
    while fields[i] do
        local add, del, path = fields[i]:match('^([^\t]+)\t([^\t]+)\t(.*)$')
        if path == '' then -- Rename numstat encodes both paths as following NUL fields.
            path = fields[i + 2]
            i = i + 2
        end
        local e = by_path[path]
        if e then
            e.additions, e.deletions, e.binary = tonumber(add) or 0, tonumber(del) or 0, add == '-'
        end
        i = i + 1
    end
    for _, path in ipairs(tokens(untracked)) do
        put(path, 'A')
    end
    table.sort(entries, function(a, b)
        return a.path < b.path
    end)
    return entries
end

local function buffer_files(root, entries)
    local seen = {}
    for _, entry in ipairs(entries) do
        seen[entry.path] = true
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[buf].modified and vim.bo[buf].buftype == '' then
            local name = vim.api.nvim_buf_get_name(buf)
            local path = native.relative(root, name)
            if path and not seen[path] then
                seen[path] = true
                table.insert(
                    entries,
                    { path = path, status = vim.uv.fs_stat(name) and 'M' or 'A', additions = 0, deletions = 0 }
                )
            end
        end
    end
    table.sort(entries, function(a, b)
        return a.path < b.path
    end)
end

-- With a pinned head, include author-only changes even if a reviewer restores
-- the base content. Include additional reviewer-only paths as a separate layer.
function M.local_source(kind, title, base, root, head)
    local src = { kind = kind, title = title, can_submit = false, root = root, base_oid = base, head_oid = head }
    local function listed(rev, tip, cb)
        local tail = tip and { rev, tip, '--' } or { rev, '--' }
        local jobs = {
            vim.list_extend({ 'diff', '--name-status', '-z', '-M', '--no-ext-diff' }, tail),
            vim.list_extend({ 'diff', '--numstat', '-z', '-M', '--no-ext-diff' }, tail),
        }
        if not tip then
            jobs[3] = { 'ls-files', '-z', '--others', '--exclude-standard' }
        end
        local count, results, bad = #jobs, {}, false
        for i, args in ipairs(jobs) do
            git.raw(args, { cwd = root }, function(out)
                count = count - 1
                if out.code ~= 0 then
                    bad = true
                end
                results[i] = out.stdout or ''
                if count == 0 then
                    cb(not bad and M.parse_files(results[1], results[2], results[3] or '') or nil)
                end
            end)
        end
    end

    function src.list_files(cb)
        if not head then
            listed(base, nil, function(entries)
                if entries then
                    buffer_files(root, entries)
                end
                cb(entries)
            end)
            return
        end
        listed(base, head, function(entries)
            if not entries then
                cb(nil)
                return
            end
            listed(head, nil, function(edits)
                if not edits then
                    cb(nil)
                    return
                end
                local seen = {}
                for _, e in ipairs(entries) do
                    seen[e.path] = true
                end
                for _, e in ipairs(edits) do
                    if not seen[e.path] then
                        e.reviewer_only = true
                        table.insert(entries, e)
                    end
                end
                buffer_files(root, entries)
                cb(entries)
            end)
        end)
    end

    function src.get_content(entry, cb)
        if entry.binary then
            cb(nil, nil, nil)
            return
        end
        local abs = native.path(root, entry.path)
        local disk = nil
        local stat = abs and vim.uv.fs_stat(abs)
        if stat and stat.type == 'file' and stat.size <= 4 * 1024 * 1024 then
            local ok, lines = pcall(vim.fn.readfile, abs)
            if ok then
                disk = lines
            end
        end
        git.show(base, entry.old_path or entry.path, root, function(before)
            if head then
                git.show(head, entry.path, root, function(pinned)
                    cb(before, disk, pinned)
                end)
            else
                cb(before, disk)
            end
        end)
    end
    return src
end

return M
