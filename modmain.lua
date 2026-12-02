GLOBAL.setmetatable(env, { __index = function(_, key) return GLOBAL.rawget(GLOBAL, key) end })

local G = GLOBAL
local prefix = "[动画补帧] "
if G.TheNet and G.TheNet:IsDedicated() then return end

local ffi = ffi

-- 临时代码：兼容旧版luajit
if not ffi then
    local success, res = pcall(require, "ffi")
    if success then
        ffi = res
    end
end

if not ffi or ffi.os ~= "Windows" or not ffi.abi("64bit") then
    G.print(prefix .. "需要 Windows x64 LuaJIT FFI，本次已跳过")
    return
end

local existing = G.rawget(G, "DST_ANIMATION_TWEEN") -- 防止重复加载
if existing then
    return
end

---加载当前模组的 DLL 已加载时直接复用
---@param dllname string DLL 文件名，包含 .dll 后缀，不包含 .pkg 后缀，例如 "dst_inputfix.dll"
---@return any module 已加载 DLL 的模块句柄（LuaJIT cdata 指针），用于 GetProcAddress 获取导出接口
---@return string runtimePath 不带 .pkg 后缀的运行 DLL 绝对路径
local function LoadModDLL(dllname)
    local G = GLOBAL
    local function Check(value, message)
        if not value then G.error(message, 0) end
    end
    ffi.cdef[[
        int __stdcall MultiByteToWideChar(unsigned int, unsigned long, const char*, int, unsigned short*, int);
        unsigned long __stdcall GetLastError(void);
        void* __stdcall LoadLibraryW(const unsigned short*);
        void* __stdcall GetModuleHandleA(const char*);
        unsigned int __stdcall GetTempFileNameW(const unsigned short*, const unsigned short*, unsigned int, unsigned short*);
        int __stdcall CopyFileW(const unsigned short*, const unsigned short*, int);
        int __stdcall MoveFileExW(const unsigned short*, const unsigned short*, unsigned long);
        int __stdcall DeleteFileW(const unsigned short*);
        void* __stdcall LoadLibraryExW(const unsigned short*, void*, unsigned long);
        int __stdcall FreeLibrary(void*);
    ]]
    local function Wide(text)
        local n = ffi.C.MultiByteToWideChar(65001, 8, text, -1, nil, 0)
        Check(n > 0, "DLL 路径不是有效 UTF-8")
        local buffer = ffi.new("unsigned short[?]", n)
        Check(ffi.C.MultiByteToWideChar(65001, 8, text, -1, buffer, n) > 0, "路径转换失败")
        return buffer
    end
    -- 返回模组内 DLL 的绝对路径和模组目录
    local function GetDLLPath(dllname)
        local id = modname:match("^workshop%-(%d+)$")
        local path
        if id then
            local injector = GameInjector
            Check(injector and G.type(injector.DS_LUAJIT_get_workshop_dir) == "function",
                "无法获取创意工坊目录：Luajit 接口不可用")
            local workshopPath = injector.DS_LUAJIT_get_workshop_dir()
            Check(G.type(workshopPath) == "string" and workshopPath ~= "",
                "无法获取创意工坊目录：Luajit 返回了无效路径")
            path = workshopPath:gsub("\\", "/"):gsub("/+$", "") .. "/" .. id
        else
            local cwd = G.CWD:gsub("\\", "/"):gsub("/+$", "")
            path = cwd:gsub("/data$", "/mods/") .. modname
        end
        return path .. "/" .. dllname, path
    end
    local runtimePath, path = GetDLLPath(dllname)
    local packagePath = runtimePath .. ".pkg"
    -- 工坊只发布 .pkg；同目录 .dll 是本地生成的运行副本，不加入上传清单
    local module = ffi.C.GetModuleHandleA(dllname)
    if module == nil then
        -- 在模组目录暂存并原子替换；既有 DLL 即使被其他进程占用也不会被截断
        local temp = ffi.new("unsigned short[32768]")
        Check(ffi.C.GetTempFileNameW(Wide(path), Wide("dif"), 0, temp) ~= 0,
            "无法在模组目录创建 DLL 暂存文件，Win32=" .. G.tonumber(ffi.C.GetLastError()))
        local function StageCheck(value, message, code)
            if not value then
                ffi.C.DeleteFileW(temp)
                G.error(message .. "，Win32=" .. G.tonumber(code), 0)
            end
        end
        local copied = ffi.C.CopyFileW(Wide(packagePath), temp, 0) ~= 0
        StageCheck(copied, "复制 DLL 包失败", ffi.C.GetLastError())
        -- 只检查可映射性，不解析依赖、不执行 DllMain；验证后立即解除映射
        local probe = ffi.C.LoadLibraryExW(temp, nil, 96) -- AS_IMAGE_RESOURCE | AS_DATAFILE_EXCLUSIVE
        StageCheck(probe ~= nil, "DLL 包无效或不完整", ffi.C.GetLastError())
        local unmapped = ffi.C.FreeLibrary(probe) ~= 0
        StageCheck(unmapped, "DLL 暂存检查清理失败", ffi.C.GetLastError())
        local replaced = ffi.C.MoveFileExW(temp, Wide(runtimePath), 9) ~= 0 -- REPLACE_EXISTING | WRITE_THROUGH
        StageCheck(replaced, "无法更新同目录 DLL，可能被另一游戏进程占用，请退出后重试", ffi.C.GetLastError())
        module = ffi.C.LoadLibraryW(Wide(runtimePath))
        Check(module ~= nil, "DLL 加载失败，Win32=" .. G.tonumber(ffi.C.GetLastError()))
    end
    return module, runtimePath
end

local function LoadNative()
    local function Check(value, message)
        if not value then G.error(message, 0) end
    end
    local module = LoadModDLL("dst_animation_tween.dll")
    ffi.cdef[[
        void* __stdcall GetProcAddress(void*, const char*);
    ]]
    local function Symbol(name, signature)
        local address = ffi.C.GetProcAddress(module, name)
        Check(address ~= nil, "DLL 缺少接口：" .. name)
        return ffi.cast(signature, address)
    end
    return {
        HS_Version = Symbol("HS_Version", "const char* (*)()"),
        HS_LastError = Symbol("HS_LastError", "const char* (*)()"),
        HS_Initialize = Symbol("HS_Initialize", "int (*)()"),
        HS_SetEnabled = Symbol("HS_SetEnabled", "int (*)(int)"),
        HS_ReadStats = Symbol("HS_ReadStats", "int (*)(uint64_t*, uint32_t)"),
    }
end

local loaded, native = G.pcall(LoadNative)
if not loaded then
    G.print(prefix .. "DLL 加载失败：" .. G.tostring(native))
    return
end
local version = ffi.string(native.HS_Version())
if version ~= "0.1.12" then
    G.print(prefix .. "DLL 版本不匹配，请完全退出游戏后重新构建或更新")
    return
end
if native.HS_Initialize() ~= 1 then
    G.print(prefix .. "原生初始化已跳过：" .. ffi.string(native.HS_LastError())
        .. "；详情见模组 logs 目录中的本轮日志")
    return
end

-- 当前 VM 存活期间由全局接口持有；VM 关闭时恢复原始取帧
-- 停用模组后的新 VM 不会执行本文件，不能等下一次 modmain 再关闭补帧
local api = {
    _vm_lifetime = ffi.gc(ffi.new("uint8_t[1]"), function()
        native.HS_SetEnabled(0)
    end),
}
function api.SetEnabled(value)
    local success = native.HS_SetEnabled(value and 1 or 0) == 1
    if not success then G.print(prefix .. "切换失败") end
    return success
end
function api.GetStats()
    local values = ffi.new("uint64_t[6]")
    if native.HS_ReadStats(values, 6) ~= 1 then return end
    local result = {
        installed = values[0] ~= 0,
        enabled = values[1] ~= 0,
        interpolated_frames = G.tonumber(values[2]),
        tweened_elements = G.tonumber(values[3]),
        sprite_swap_matches = G.tonumber(values[4]),
        frame_geometry_frames = G.tonumber(values[5]),
    }
    G.print(prefix .. G.string.format("installed=%s enabled=%s interpolated_frames=%d tweened_elements=%d sprite_swap_matches=%d frame_geometry_frames=%d",
        G.tostring(result.installed), G.tostring(result.enabled), result.interpolated_frames,
        result.tweened_elements, result.sprite_swap_matches, result.frame_geometry_frames))
    return result
end
-- 当前 VM 持有原生接口；LoadLibrary 引用、DLL 和钩子常驻到进程退出
G.rawset(G, "DST_ANIMATION_TWEEN", api)
api.SetEnabled(true)