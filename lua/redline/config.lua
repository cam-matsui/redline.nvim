---Plugin configuration: defaults, validation, and access.

local M = {}

---@class redline.KeymapConfig
---@field enabled boolean set to false to define all mappings yourself via <Plug>
---@field brackets boolean install default review-pane bracket motions if unmapped
---@field browse string
---@field help string
---@field comment string
---@field suggest string
---@field edit string
---@field delete string
---@field reply string
---@field toggle_threads string toggle the discussion under the cursor
---@field toggle_all_threads string toggle discussions throughout the review
---@field next_comment string
---@field prev_comment string
---@field next_file string
---@field prev_file string
---@field open_file string
---@field export string
---@field submit string
---@field refresh string
---@field filter_owned string toggle the "files owned by me" filter (PR reviews)
---@field overview string open the PR overview screen (PR reviews)
---@field close string

---@class redline.Config
---@field view 'inline'|'split' initial review view
---@field diff { style: 'subtle'|'native', word_highlight: boolean } split-only styling
---@field threads { expanded: 'unresolved'|'all'|'none' } initial inline discussion display
---@field default_base string|nil base ref for `:Review branch`; nil auto-detects origin/HEAD
---@field projects_root string|nil parent directory of local checkouts for PR reviews
---@field repo_aliases table<string, string> GitHub owner/repo to local project directory
---@field panel { position: 'left'|'right', width: integer }
---@field keymaps redline.KeymapConfig leader mappings, active only in review tabs
---@field export { destination: 'buffer'|'register'|string, preamble: boolean } where `:Review export` writes (a relative file path resolves against the repo root); `preamble` prepends agent-facing instructions
---@field auto_refresh boolean re-read the working tree when Neovim regains focus (agent-review loop)
---@field gh { cmd: string } gh CLI executable
---@field signs { comment: string } sign-column marker for commented lines

---@type redline.Config
local defaults = {
    view = 'inline',
    threads = { expanded = 'unresolved' },
    default_base = nil,
    projects_root = nil,
    repo_aliases = {},
    panel = { position = 'right', width = 38 },
    diff = { style = 'subtle', word_highlight = true },
    keymaps = {
        enabled = true,
        brackets = true,
        browse = '<leader>rw',
        help = '<leader>r?',
        comment = '<leader>rc',
        suggest = '<leader>rg',
        edit = '<leader>re',
        delete = '<leader>rD',
        reply = '<leader>rr',
        next_comment = '<leader>r]',
        prev_comment = '<leader>r[',
        next_file = '<leader>rn',
        prev_file = '<leader>rp',
        open_file = '<leader>rb',
        export = '<leader>rX',
        submit = '<leader>rs',
        refresh = '<leader>rR',
        filter_owned = '<leader>rm',
        overview = '<leader>ro',
        close = '<leader>rq',
        split = '<leader>rd',
        files = '<leader>rf',
        sync = '<leader>ry',
        resolve = '<leader>rx',
        toggle_threads = '<leader>rt',
        toggle_all_threads = '<leader>rT',
    },
    export = { destination = 'buffer', preamble = true },
    auto_refresh = false,
    gh = { cmd = 'gh' },
    signs = { comment = '┃' },
}

---@type redline.Config
local options = vim.deepcopy(defaults)

---Warn about unknown keys in tables with a fixed schema.
---@param user table
---@param reference table the corresponding defaults subtree
---@param prefix string dotted path for messages
local function warn_unknown(user, reference, prefix)
    if type(user) ~= 'table' then
        return
    end
    for key, value in pairs(user) do
        local optional = prefix == '' and (key == 'default_base' or key == 'projects_root')
        local dynamic = prefix == '' and key == 'repo_aliases'
        if reference[key] == nil and not optional then
            vim.notify(
                ('redline: unknown config option %q — ignored (typo?)'):format(prefix .. key),
                vim.log.levels.WARN
            )
        elseif not dynamic and type(value) == 'table' and type(reference[key]) == 'table' then
            warn_unknown(value, reference[key], prefix .. key .. '.')
        end
    end
end

local function validate_projects(opts)
    vim.validate('projects_root', opts.projects_root, function(path)
        return path == nil or (type(path) == 'string' and path ~= '' and not path:find('\0', 1, true))
    end, 'a non-empty path or nil')
    if opts.projects_root then
        opts.projects_root = vim.fs.normalize(vim.fs.abspath(opts.projects_root), { expand_env = false })
    end
    vim.validate('repo_aliases', opts.repo_aliases, 'table')
    local aliases = {}
    for slug, name in pairs(opts.repo_aliases) do
        vim.validate('repo_aliases key', slug, function(key)
            return type(key) == 'string' and key:match('^[%w_.-]+/[%w_.-]+$') ~= nil
        end, 'an owner/repository')
        vim.validate('repo_aliases.' .. slug, name, require('redline.projects').valid_name, 'a single directory name')
        local key = slug:lower()
        assert(not aliases[key] or aliases[key] == name, 'redline: conflicting repo aliases for ' .. key)
        aliases[key] = name
    end
    opts.repo_aliases = aliases
end

---Merge user options over defaults. Safe to call more than once.
---@param opts? table
function M.setup(opts)
    warn_unknown(opts or {}, defaults, '')
    local merged = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts or {})
    validate_projects(merged)
    vim.validate('threads', merged.threads, 'table')
    vim.validate('threads.expanded', merged.threads.expanded, function(mode)
        return mode == 'unresolved' or mode == 'all' or mode == 'none'
    end, "'unresolved', 'all', or 'none'")
    options = merged
    vim.validate('view', options.view, function(v)
        return require('redline.render').renderers[v] ~= nil
    end, "a registered renderer ('inline' or 'split')")
    vim.validate('panel.width', options.panel.width, 'number')
    vim.validate('diff.style', options.diff.style, function(value)
        return value == 'subtle' or value == 'native'
    end, "'subtle' or 'native'")
    vim.validate('diff.word_highlight', options.diff.word_highlight, 'boolean')
    vim.validate('export.destination', options.export.destination, 'string')
    vim.validate('export.preamble', options.export.preamble, 'boolean')
    vim.validate('auto_refresh', options.auto_refresh, 'boolean')
    vim.validate('keymaps.enabled', options.keymaps.enabled, 'boolean')
    vim.validate('keymaps.brackets', options.keymaps.brackets, 'boolean')
    vim.validate('gh.cmd', options.gh.cmd, 'string')
    if vim.g.loaded_redline then
        require('redline.command').install_defaults()
    end
end

---@return redline.Config
function M.get()
    return options
end

return M
