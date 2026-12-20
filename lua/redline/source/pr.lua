local git = require('redline.git')
local gh = require('redline.gh')
local projects = require('redline.projects')
local M = {}

local function number(digits)
    local n = tonumber(digits)
    return n and n > 0 and n < 2 ^ 53 and n or nil
end

function M.parse(arg)
    if arg == nil then
        return
    end
    arg = tostring(arg)
    local host, owner, repo, digits, suffix = arg:match('^https?://([^/%s]+)/([^/%s]+)/([^/%s]+)/pull/(%d+)(.*)$')
    if not host then
        owner, repo, digits, suffix = arg:match('^github%.com/([^/%s]+)/([^/%s]+)/pull/(%d+)(.*)$')
        host = 'github.com'
    end
    if owner then
        local n = number(digits)
        if n and (suffix == '' or suffix:match('^[/#?]')) then
            return n, owner, repo, host
        end
        return
    end
    return number(arg:match('^#?(%d+)$'))
end

local function message(err)
    vim.notify('redline: ' .. err, vim.log.levels.ERROR)
end

local function fetch(root, remote, ref, cb)
    local done = require('redline.activity').begin('open', 'Fetching PR revisions')
    git.raw({ 'fetch', '--no-tags', '--no-write-fetch-head', '--', remote, ref }, { cwd = root }, function(out)
        done()
        cb(out.code == 0, out.stderr)
    end)
end

local function ensure(root, remote, oid, fallback, cb)
    git.resolve(root, oid, function(known)
        if known == oid then
            cb(true)
            return
        end
        local function verify()
            git.resolve(root, oid, function(found)
                cb(found == oid)
            end)
        end
        fetch(root, remote, oid, function(ok)
            if ok or not fallback then
                verify()
                return
            end
            fetch(root, remote, fallback, verify)
        end)
    end)
end

local function managed_clone(pr, cb)
    local clone = vim.fs.joinpath(
        vim.fn.stdpath('data'),
        'redline',
        'clones',
        vim.fn.sha256(pr.host .. '/' .. pr.owner .. '/' .. pr.repo)
    )
    local url = ('https://%s/%s/%s.git'):format(pr.host, pr.owner, pr.repo)
    if vim.uv.fs_stat(clone .. '/HEAD') then
        cb(clone, 'origin')
        return
    end
    vim.ui.select(
        { 'Create managed clone', 'Cancel' },
        { prompt = 'Review ' .. pr.owner .. '/' .. pr.repo .. ' outside a local clone?' },
        function(choice)
            if choice ~= 'Create managed clone' then
                return
            end
            vim.fn.mkdir(vim.fs.dirname(clone), 'p', 448)
            local done = require('redline.activity').begin('open', 'Cloning PR repository')
            git.raw({ 'clone', '--bare', '--', url, clone }, {}, function(out)
                done()
                if out.code == 0 then
                    cb(clone, 'origin')
                else
                    message(vim.trim(out.stderr or 'Clone failed'))
                end
            end)
        end
    )
end

local status = { added = 'A', removed = 'D', modified = 'M', changed = 'M', renamed = 'R', copied = 'C' }

local function source(pr, workspace)
    local root = workspace.root
    local src = {
        kind = 'pr',
        title = ('PR #%d: %s'):format(pr.number, pr.title),
        can_submit = true,
        pr = pr,
        workspace = workspace,
        base_oid = pr.comparison_base,
        head_oid = pr.head_oid,
    }
    local files_cache
    function src.list_files(cb)
        if files_cache then
            cb(vim.deepcopy(files_cache))
            return
        end
        local endpoint = ('repos/%s/%s/pulls/%d/files'):format(pr.owner, pr.repo, pr.number)
        gh.api(
            endpoint,
            { paginate = true, cwd = root, host = pr.host, label = 'Loading changed files' },
            function(files)
                if not files then
                    cb(nil)
                    return
                end
                local entries, known = {}, {}
                for _, f in ipairs(files) do
                    known[f.filename] = true
                    if type(f.patch) == 'string' then
                        pr.patches[f.filename] = f.patch
                    end
                    table.insert(entries, {
                        path = f.filename,
                        status = status[f.status] or 'M',
                        old_path = f.previous_filename,
                        additions = f.additions or 0,
                        deletions = f.deletions or 0,
                        verified = true,
                    })
                end
                local function finish()
                    files_cache = entries
                    cb(vim.deepcopy(entries))
                end
                if #files < 3000 then
                    finish()
                    return
                end
                git.raw(
                    { 'diff', '--name-status', '-z', '-M', pr.comparison_base, pr.head_oid, '--' },
                    { cwd = root },
                    function(out)
                        if out.code == 0 then
                            for _, e in ipairs(require('redline.source').parse_files(out.stdout, '', '')) do
                                if not known[e.path] then
                                    table.insert(entries, e)
                                end
                            end
                        end
                        finish()
                    end
                )
            end
        )
    end

    function src.get_content(entry, cb)
        local function with_head(base)
            local patch = pr.patches[entry.path]
            if patch and entry.status ~= 'A' then
                local _, ok = require('redline.suggestions').eligible(patch, 'LEFT', base or {})
                if not ok then
                    entry.comparison_unverified = true
                    base = nil
                end
            end
            if entry.status == 'D' then
                cb(base, nil, nil)
                return
            end
            git.show(pr.head_oid, entry.path, root, function(head)
                cb(base, head, head)
            end)
        end
        if entry.status == 'A' then
            with_head(nil)
            return
        end
        git.show(pr.comparison_base, entry.old_path or entry.path, root, with_head)
    end

    function src.threads(cb)
        require('redline.github').threads(pr, cb)
    end

    function src.owned(paths, cb)
        local locations = { '.github/CODEOWNERS', 'CODEOWNERS', 'docs/CODEOWNERS' }
        local function next_path(i)
            if not locations[i] then
                cb(nil)
                return
            end
            git.show(pr.base_oid, locations[i], root, function(lines)
                if not lines then
                    next_path(i + 1)
                    return
                end
                local owners = require('redline.codeowners')
                gh.viewer_handles(function(handles)
                    cb(owners.owned_by(owners.parse(table.concat(lines, '\n')), paths, handles))
                end)
            end)
        end
        next_path(1)
    end
    return src
end

local function start_meta(meta, pr, root, remote, opts)
    pr.number, pr.title, pr.node_id = meta.number, meta.title, meta.id
    pr.head_oid, pr.base_oid = meta.headRefOid, meta.baseRefOid
    pr.base_ref, pr.author = meta.baseRefName, meta.author and meta.author.login
    pr.url, pr.patches = meta.url, {}
    local function prepare(root, remote)
        ensure(root, remote, pr.head_oid, ('refs/pull/%d/head'):format(pr.number), function(ok)
            if not ok then
                message('Cannot fetch the pinned PR head')
                return
            end
            ensure(root, remote, pr.base_oid, 'refs/heads/' .. pr.base_ref, function(base_ok)
                if not base_ok then
                    message('Cannot fetch the pinned PR base')
                    return
                end
                git.run({ 'merge-base', pr.base_oid, pr.head_oid }, { cwd = root }, function(lines)
                    if not lines or not lines[1] then
                        message('Cannot determine the PR comparison base')
                        return
                    end
                    pr.comparison_base = lines[1]
                    require('redline.workspace').prepare(
                        root,
                        pr.head_oid,
                        pr.url .. '\n' .. pr.base_oid,
                        function(w, err)
                            if not w then
                                message(err)
                                return
                            end
                            pr.workspace = w.root
                            require('redline.session').start(source(pr, w), w.root, opts)
                        end
                    )
                end)
            end)
        end)
    end
    if root then
        prepare(root, remote)
    else
        managed_clone(pr, prepare)
    end
end

function M.start(arg, opts)
    if vim.fn.executable(require('redline.config').get().gh.cmd) ~= 1 then
        message('PR review needs the gh CLI')
        return
    end
    opts = opts or {}
    local n, owner, repo, host = M.parse(arg)
    if opts.project and (not n or owner) then
        message('Expected :Review pr <repository> <number>')
        return
    end
    if arg ~= nil and not n then
        message('Invalid PR reference: ' .. tostring(arg))
        return
    end
    local cwd = opts.cwd or vim.fn.getcwd()
    local function query(selector, root, requested, remote)
        gh.pr_view(selector, root or cwd, function(meta)
            if not meta then
                return
            end
            local _, actual_owner, actual_repo, actual_host = M.parse(meta.url)
            if not actual_owner then
                message('Could not resolve the PR repository')
                return
            end
            local pr = { owner = actual_owner, repo = actual_repo, host = actual_host }
            local function open(checkout, fetch_remote)
                start_meta(meta, pr, checkout, fetch_remote, opts)
            end
            if requested then
                if projects.slug(requested) == projects.slug(pr) then
                    open(root, remote)
                else
                    -- An old URL can redirect to a renamed or transferred repository.
                    projects.for_url(cwd, pr, open)
                end
            else
                projects.remote(root, pr, function(matching)
                    open(matching and root or nil, matching)
                end)
            end
        end)
    end
    if owner then
        local pr = { owner = owner, repo = repo, host = host }
        local selector = ('https://%s/%s/%s/pull/%d'):format(host, owner, repo, n)
        projects.for_url(cwd, pr, function(root, remote)
            query(selector, root, pr, remote)
        end)
    elseif opts.project then
        projects.named(cwd, opts.project, function(root, err)
            if root then
                query(tostring(n), root)
            else
                message(err)
            end
        end)
    else
        git.root(function(root)
            if not root then
                return
            end
            if n then
                query(tostring(n), root)
                return
            end
            gh.pr_list(root, function(prs)
                if not prs or #prs == 0 then
                    vim.notify('redline: no open PRs')
                    return
                end
                vim.ui.select(prs, {
                    prompt = 'Review PR',
                    format_item = function(pr)
                        return ('#%d %s'):format(pr.number, pr.title)
                    end,
                }, function(choice)
                    if choice then
                        query(tostring(choice.number), root)
                    end
                end)
            end)
        end, false, cwd)
    end
end

function M.requests()
    gh.review_requests(function(prs)
        if not prs or #prs == 0 then
            vim.notify('redline: no PRs waiting on your review')
            return
        end
        vim.ui.select(prs, {
            prompt = 'PRs awaiting review',
            format_item = function(pr)
                return ('#%d %s'):format(pr.number, pr.title)
            end,
        }, function(choice)
            if choice then
                M.start(choice.url)
            end
        end)
    end)
end

return M
