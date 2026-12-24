local M = {}

---Normalize a path or suffix per Binary Protocol v2:
---1. Replace `\` with `/` and collapse repeated `/` (`//` -> `/`).
---2. Repeatedly strip leading `/` and leading `./`.
---3. Collapse internal `/./` segments in a loop so repeated segments like
---   `"src/././app.js"` normalize to `"src/app.js"`.
---4. Reject empty results, standalone `"."`, trailing `"/"`, trailing `"/."`,
---   and any `".."` path segment (`".."`, `"../x"`, `"x/../y"`, `"x/.."`).
---Dot-files and segments containing `.` or `..` (e.g. `".env"`, `"src/.env"`,
---`"foo."`, `"[...slug].tsx"`, `"foo..bar"`, `"a/..hidden/b"`) are allowed.
---@param raw_path string
---@return string? norm_path
---@return string? err
M.normalize = function(raw_path)
  if type(raw_path) ~= 'string' or #raw_path == 0 then
    return nil, 'path must not be empty'
  end

  local s = raw_path:gsub('\\', '/'):gsub('/+', '/')

  while true do
    if s:sub(1, 1) == '/' then
      s = s:sub(2)
    elseif s:sub(1, 2) == './' then
      s = s:sub(3)
    else
      break
    end
  end

  while s:find('/./', 1, true) do
    s = s:gsub('/%./', '/')
  end

  if #s == 0 then
    return nil, 'path must not be empty'
  end

  if s == '.' then
    return nil, 'path must not be "."'
  end

  if s:sub(-1) == '/' then
    return nil, 'path must not have a trailing slash'
  end

  if s:sub(-2) == '/.' then
    return nil, 'path must not end with "/."'
  end

  if s == '..' or s:sub(1, 3) == '../' or s:sub(-3) == '/..' or s:find('/../', 1, true) ~= nil then
    return nil, 'path must not contain ".." segments'
  end

  return s, nil
end

---Check whether an already-normalized file path matches an already-normalized suffix
---case-sensitively on `/` segment boundaries.
---@param norm_file string
---@param norm_suffix string
---@return boolean
M.matches_suffix = function(norm_file, norm_suffix)
  local suffix_len = #norm_suffix
  local file_len = #norm_file

  if suffix_len == 0 or file_len < suffix_len then
    return false
  end

  if file_len == suffix_len then
    return norm_file == norm_suffix
  end

  return norm_file:sub(-suffix_len - 1, -suffix_len - 1) == '/' and norm_file:sub(-suffix_len) == norm_suffix
end

return M
