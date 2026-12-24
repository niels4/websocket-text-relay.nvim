local MiniTest = require('mini.test')
local path_match = require('websocket-text-relay.websocket.path-match')

local eq = MiniTest.expect.equality

local T = MiniTest.new_set()

T['normalize'] = MiniTest.new_set()

T['normalize']['replaces backslashes with forward slashes'] = function()
  local norm, err = path_match.normalize('src\\app.js')
  eq(err, nil)
  eq(norm, 'src/app.js')

  local win_norm, win_err = path_match.normalize('C:\\Users\\dev\\app.js')
  eq(win_err, nil)
  eq(win_norm, 'C:/Users/dev/app.js')
end

T['normalize']['collapses repeated forward slashes'] = function()
  local norm, err = path_match.normalize('a//b///c.js')
  eq(err, nil)
  eq(norm, 'a/b/c.js')

  local mixed_norm, mixed_err = path_match.normalize('a\\\\b\\/c.js')
  eq(mixed_err, nil)
  eq(mixed_norm, 'a/b/c.js')
end

T['normalize']['strips repeated leading slashes and dot-slashes'] = function()
  local cases = {
    { input = '///app.js', expected = 'app.js' },
    { input = './app.js', expected = 'app.js' },
    { input = '././app.js', expected = 'app.js' },
    { input = '/././app.js', expected = 'app.js' },
    { input = '././src/app.js', expected = 'src/app.js' },
    { input = '//././src//app.js', expected = 'src/app.js' },
  }

  for _, case in ipairs(cases) do
    local norm, err = path_match.normalize(case.input)
    eq(err, nil)
    eq(norm, case.expected)
  end
end

T['normalize']['collapses internal dot segments'] = function()
  local cases = {
    { input = 'src/./app.js', expected = 'src/app.js' },
    { input = 'src/././app.js', expected = 'src/app.js' },
    { input = 'a/./b/./c.js', expected = 'a/b/c.js' },
    { input = 'a\\.\\b\\.\\c.js', expected = 'a/b/c.js' },
  }

  for _, case in ipairs(cases) do
    local norm, err = path_match.normalize(case.input)
    eq(err, nil)
    eq(norm, case.expected)
  end
end

T['normalize']['allows dot-files, trailing-dot names, and double-dots inside segments'] = function()
  local allowed = {
    '.env',
    'src/.env',
    'foo.',
    '[...slug].tsx',
    'foo..bar',
    'a/..hidden/b',
    'a/hidden../b',
  }

  for _, input in ipairs(allowed) do
    local norm, err = path_match.normalize(input)
    eq(err, nil)
    eq(norm, input)
  end
end

T['normalize']['rejects empty, dot, trailing slash, trailing dot segment, and parent segments'] = function()
  local rejected = {
    '',
    '/',
    '///',
    './',
    '././',
    '.',
    './.',
    '/.',
    'dir/.',
    'dir\\.',
    'src/./.',
    'src/././.',
    'dir/',
    './dir/',
    'dir\\',
    '..',
    '../x',
    'x/../y',
    'x/..',
    './../x',
    'a\\..\\b',
  }

  for _, input in ipairs(rejected) do
    local norm, err = path_match.normalize(input)
    eq(norm, nil)
    eq(type(err), 'string')
    ---@cast err string
    eq(#err > 0, true)
  end
end

T['matches_suffix'] = MiniTest.new_set()

T['matches_suffix']['matches exact path and nested segment boundaries'] = function()
  eq(path_match.matches_suffix('app.js', 'app.js'), true)
  eq(path_match.matches_suffix('src/app.js', 'src/app.js'), true)
  eq(path_match.matches_suffix('a/b/src/app.js', 'src/app.js'), true)
  eq(path_match.matches_suffix('a/b/src/app.js', 'app.js'), true)
end

T['matches_suffix']['rejects partial segment matches'] = function()
  eq(path_match.matches_suffix('myapp.js', 'app.js'), false)
  eq(path_match.matches_suffix('xsrc/app.js', 'src/app.js'), false)
  eq(path_match.matches_suffix('a/xsrc/app.js', 'src/app.js'), false)
end

T['matches_suffix']['is case-sensitive'] = function()
  eq(path_match.matches_suffix('App.js', 'app.js'), false)
  eq(path_match.matches_suffix('Src/app.js', 'src/app.js'), false)
  eq(path_match.matches_suffix('a/Src/app.js', 'src/app.js'), false)
end

T['matches_suffix']['rejects suffix longer than file or empty strings'] = function()
  eq(path_match.matches_suffix('app.js', 'src/app.js'), false)
  eq(path_match.matches_suffix('', 'app.js'), false)
  eq(path_match.matches_suffix('app.js', ''), false)
  eq(path_match.matches_suffix('', ''), false)
end

return T
