ZipInfoShell
============

资源管理器右键菜单扩展：为 .zip / .7z / .rar / .gz / .tar 文件显示压缩包
概要信息（总文件数、首层文件/目录数），并给出建议的解压方式。


目录内容
--------
ZipInfoShell.dll      扩展主体（构建产物，必须存在）
SevenZipSharp.dll     托管依赖（构建产物，必须存在）
7z.dll                原生解压库（需与系统位数一致：64 位系统用 x64）
install.ps1           安装/卸载/打包/体检的实际执行脚本
reg.cmd               注册（双击即可，会自动请求管理员权限）
unreg.cmd             注销（双击即可，会自动请求管理员权限）
pack.cmd              重新构建并把产物收集到本目录
check.cmd             环境体检，不修改任何设置

注册使用系统自带的 RegAsm（%WINDIR%\Microsoft.NET\Framework64\v4.0.30319），
本目录不再附带 RegAsm.exe。


常见问题：reg.cmd 报 RA0000
---------------------------
RA0000 表示 RegAsm 找不到程序集或它的某个依赖项。逐项确认：

1. 本目录是否同时存在 ZipInfoShell.dll 和 SevenZipSharp.dll
   只有 7z.dll 是不够的。缺少时运行 pack.cmd 重新收集。

2. 是否在“生成解决方案”之后没有同步产物
   从某个版本起，构建完成后会自动把产物复制到本目录。
   如果构建时提示 DLL 被资源管理器加载，说明扩展正在使用中，
   先运行 unreg.cmd，再重新构建。

3. .NET Framework 是否安装
   项目目标为 .NET Framework 4.8。未安装时 RegAsm 无法工作，
   运行 check.cmd 会直接给出提示。

4. 是否缺少管理员权限
   机器级注册需要写入 HKCR。reg.cmd 会自动请求提权；
   若环境不允许提权（例如公司受管控的设备），改用：

       powershell -ExecutionPolicy Bypass -File install.ps1 -Action Register -Scope User

   用户级注册只对当前用户生效，不需要管理员权限；
   卸载时同样要加 -Scope User。

5. 32 位与 64 位
   64 位系统上资源管理器是 64 位进程，扩展必须是 AnyCPU
   或 x64，7z.dll 也必须是 x64。check.cmd 会指出位数不匹配。


验证与排错
----------
    check.cmd

依次输出：系统位数、.NET 版本、RegAsm 路径、install 目录是否完整、
程序集模式、7z.dll 架构、CLSID 注册情况、各扩展名挂载情况。

注册成功但右键菜单不出现时，重点看两项：
  - CodeBase 是否指向本目录的 ZipInfoShell.dll
  - 扩展名是否已挂载到 ContextMenuHandlers


卸载
----
    unreg.cmd

即使 ZipInfoShell.dll 已丢失，unreg.cmd 也会直接清理注册表：
CLSID（含 32 位视图）以及各扩展名的 ContextMenuHandlers 挂载。
