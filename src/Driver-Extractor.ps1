<#
.SYNOPSIS
    Driver Extractor - Take the drivers out of driver installers and this PC, each labelled with what it is for.

.DESCRIPTION
    PowerShell/WPF tool for extracting and labelling Windows drivers.

    Installers (.exe, .zip, .cab, .msi, .7z) are unpacked with 7-Zip (and Windows' own tools) into a
    temporary folder, never run. Every driver .inf inside is read for its kind, devices, maker and
    version, and only the files each .inf needs are saved. This PC's own drivers are copied out with
    DISM. Saved sets have the same drivers.json as Driver Extractor, so Driver Extractor and Fresh Start can
    read them, and an "Install these drivers.cmd" that puts them on with pnputil.

    Project layout (house style):
        <project>\Source\               the git repo (this script is in Source\src\)
        <project>\Source\assets\        icon (.ico) and logo (.png)
        <project>\Builds\               "Driver Extractor v<version>\" release folders, their zips and
                                        "Driver Extractor.lnk", made by Build.cmd (no exe)
    Settings and data: %APPDATA%\Driver Extractor

.NOTES
    Author:    Jason Rhodes
    Copyright: (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
    Version:   see $script:AppVersion below and CHANGELOG.md
    Runs in Windows PowerShell 5.1 on an STA thread (WPF needs it).
#>

#Requires -Version 5.1

$ErrorActionPreference = 'Stop'

# The version lives here and in CHANGELOG.md; Build.cmd stops if they disagree.
# Two-digit minor: 1.00, 1.01 ... 1.10. The release folder is "Driver Extractor v<version>".
$script:AppName     = 'Driver Extractor'
$script:AppVersion  = '1.01'
$script:Description = 'PowerShell/WPF tool for extracting and labelling Windows drivers'
$script:Copyright   = 'Copyright (c) 2026 Jason Rhodes'
$script:RepoUrl     = 'https://github.com/jason4bury/Driver-Extractor'
$script:IsPrivate   = $false   # private tools keep their data in <project>\Data, inside the vault
$script:AppId       = 'jason4bury.Driver-Extractor'   # taskbar ID; the shortcut made by New-DriverExtractorShortcut.ps1 uses the same one


# ---------------------------------------------------------------------------
#  Where is everything? No exe: this script runs from Source\src\ (while
#  developing) or from a release folder, Builds\Driver Extractor v<version>\ (or
#  wherever the release zip was unpacked), with assets\ beside it.
# ---------------------------------------------------------------------------
# WPF needs an STA thread. Started any other way, restart in Windows PowerShell with -STA.
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"")
    return
}

# One taskbar button with the tool's own icon (not PowerShell's), and pinning it pins the tool.
try {
    Add-Type -Namespace 'HomeTool' -Name 'Shell' -MemberDefinition '[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);'
    [void][HomeTool.Shell]::SetCurrentProcessExplicitAppUserModelID($script:AppId)
} catch { Write-Verbose "No taskbar ID: $($_.Exception.Message)" }

$script:ProgramDir = Split-Path -Parent $PSCommandPath
$script:AssetsDir  = @((Join-Path $script:ProgramDir 'assets'), (Join-Path (Split-Path -Parent $script:ProgramDir) 'assets')) |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $script:AssetsDir) { $script:AssetsDir = Join-Path $script:ProgramDir 'assets' }

function Get-DataDir {
    <# Public tools: %APPDATA%\<App Name>. Private tools: <project>\Data, beside Source\ and
       Builds\, so nothing is written to the unencrypted drive. Never inside Source\ (keeps
       personal data out of git) or a release folder (each version has its own, so data kept
       there would be left behind by the next version). #>
    if (-not $script:IsPrivate) { return (Join-Path $env:APPDATA $script:AppName) }
    $up = Split-Path -Parent $script:ProgramDir
    # Source\src\<script> or Builds\<App> v<x.yy>\<script>: <project> is two levels up.
    if (@('Source', 'Builds') -contains (Split-Path -Leaf $up)) { return (Join-Path (Split-Path -Parent $up) 'Data') }
    return (Join-Path $script:ProgramDir 'Data')   # an unpacked release zip somewhere else
}
$script:DataDir      = Get-DataDir
$script:SettingsPath = Join-Path $script:DataDir 'settings.json'
$script:LogPath      = Join-Path $script:DataDir "$($script:AppName).log"
if (-not (Test-Path -LiteralPath $script:DataDir)) { New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null }


Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, Microsoft.VisualBasic

# ---------------------------------------------------------------------------
#  Home Tools folder picker (shared helper, v1.00)
#
#  Windows' own Explorer-style "Select Folder" box (IFileOpenDialog with
#  FOS_PICKFOLDERS) in place of the old "Browse For Folder" tree.
#
#  HomeTools.FolderDialog has the same members as
#  System.Windows.Forms.FolderBrowserDialog, so a tool swaps
#      New-Object System.Windows.Forms.FolderBrowserDialog
#  for
#      New-Object HomeTools.FolderDialog
#  and keeps the rest of its code (Description, SelectedPath, ShowDialog,
#  Dispose, the "-eq 'OK'" checks).
#
#  - Description becomes the box's title; SelectedPath is where it opens
#    (or the nearest folder above it that still exists).
#  - ShowDialog() / ShowDialog($owner): $owner can be a WinForms form, a WPF
#    window, a window handle or nothing (then the active window owns it).
#  - Returns [System.Windows.Forms.DialogResult] OK / Cancel when WinForms is
#    loaded, or the text 'OK' / 'Cancel' when it isn't (compares the same).
#  - No generic collections, so it compiles in Windows PowerShell 5.1 and
#    PowerShell 7 alike.
#
#  Canonical copy: E:\Created\_shared\Folder-Picker\Folder-Picker.ps1.
#  Tools are single-file builds, so each tool carries its own copy of this block.
# ---------------------------------------------------------------------------
if (-not ('HomeTools.FolderDialog' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
namespace HomeTools {
    [ComImport, Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")] internal class FileOpenDialogCom { }
    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IShellItem {
        void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
        void GetParent(out IShellItem ppsi);
        void GetDisplayName(uint sigdnName, [MarshalAs(UnmanagedType.LPWStr)] out string ppszName);
        void GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
        void Compare(IShellItem psi, uint hint, out int piOrder);
    }
    [ComImport, Guid("42f85136-db7e-439c-85f1-e4075d135fc8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IFileOpenDialog {
        [PreserveSig] int Show(IntPtr parent);
        void SetFileTypes(uint cFileTypes, IntPtr rgFilterSpec);
        void SetFileTypeIndex(uint iFileType);
        void GetFileTypeIndex(out uint piFileType);
        void Advise(IntPtr pfde, out uint pdwCookie);
        void Unadvise(uint dwCookie);
        void SetOptions(uint fos);
        void GetOptions(out uint pfos);
        void SetDefaultFolder(IShellItem psi);
        void SetFolder(IShellItem psi);
        void GetFolder(out IShellItem ppsi);
        void GetCurrentSelection(out IShellItem ppsi);
        void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
        void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
        void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
        void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
        void GetResult(out IShellItem ppsi);
    }
    public class FolderDialog : IDisposable {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        private static extern void SHCreateItemFromParsingName(string pszPath, IntPtr pbc, ref Guid riid, out IShellItem ppv);
        [DllImport("user32.dll")] private static extern IntPtr GetActiveWindow();

        public string Description = "";
        public string SelectedPath = "";
        public string InitialDirectory = "";
        public string OkButtonLabel = "";
        public bool ShowNewFolderButton = true;      // kept for FolderBrowserDialog code; the new box always has New folder
        public bool UseDescriptionForTitle = true;
        public bool AutoUpgradeEnabled = true;      // kept for FolderBrowserDialog code; always the new box
        public object RootFolder;                    // kept for FolderBrowserDialog code; not used
        public object Tag;

        public object ShowDialog() { return ShowDialog(null); }

        public object ShowDialog(object owner) {
            IFileOpenDialog dlg = (IFileOpenDialog)new FileOpenDialogCom();
            try {
                uint options;
                dlg.GetOptions(out options);
                dlg.SetOptions(options | 0x20 | 0x40 | 0x800);   // pick folders, file system only, must exist
                if (!string.IsNullOrEmpty(Description)) { dlg.SetTitle(Description.Replace("\r", " ").Replace("\n", " ")); }
                if (!string.IsNullOrEmpty(OkButtonLabel)) { dlg.SetOkButtonLabel(OkButtonLabel); }
                string start = NearestFolder(string.IsNullOrEmpty(SelectedPath) ? InitialDirectory : SelectedPath);
                if (start != null) {
                    try { Guid g = typeof(IShellItem).GUID; IShellItem item; SHCreateItemFromParsingName(start, IntPtr.Zero, ref g, out item); dlg.SetFolder(item); }
                    catch (Exception) { }
                }
                if (dlg.Show(OwnerHandle(owner)) != 0) { return Result("Cancel"); }
                IShellItem result;
                dlg.GetResult(out result);
                string path;
                result.GetDisplayName(0x80058000, out path);   // SIGDN_FILESYSPATH
                SelectedPath = path;
                return Result("OK");
            } finally { Marshal.ReleaseComObject(dlg); }
        }

        public void Reset() { Description = ""; SelectedPath = ""; InitialDirectory = ""; OkButtonLabel = ""; }
        public void Dispose() { }

        private static string NearestFolder(string path) {
            try {
                string p = string.IsNullOrEmpty(path) ? null : path.Trim().Trim('"');
                while (!string.IsNullOrEmpty(p)) {
                    if (Directory.Exists(p)) { return p; }
                    p = Path.GetDirectoryName(p);
                }
            } catch (Exception) { }
            return null;
        }

        private static IntPtr OwnerHandle(object owner) {
            try {
                if (owner is IntPtr) { return (IntPtr)owner; }
                if (owner != null) {
                    PropertyInfo h = owner.GetType().GetProperty("Handle");
                    if (h != null && h.PropertyType == typeof(IntPtr)) { return (IntPtr)h.GetValue(owner, null); }
                    Type helper = FindType("System.Windows.Interop.WindowInteropHelper");   // WPF window
                    if (helper != null) {
                        object w = Activator.CreateInstance(helper, new object[] { owner });
                        return (IntPtr)helper.GetProperty("Handle").GetValue(w, null);
                    }
                }
            } catch (Exception) { }
            return GetActiveWindow();
        }

        private static object Result(string name) {
            Type t = FindType("System.Windows.Forms.DialogResult");
            if (t != null) { return Enum.Parse(t, name); }
            return name;
        }

        private static Type FindType(string fullName) {
            foreach (Assembly a in AppDomain.CurrentDomain.GetAssemblies()) {
                Type t = a.GetType(fullName, false);
                if (t != null) { return t; }
            }
            return null;
        }
    }
}
'@
}


# ---------------------------------------------------------------------------
#  Small helpers
# ---------------------------------------------------------------------------
function Write-AppLog {
    param([string]$Message)
    try { Add-Content -LiteralPath $script:LogPath -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8 }
    catch { Write-Verbose "Couldn't write the log: $($_.Exception.Message)" }
}

function Get-AssetImage {
    <# A frozen BitmapImage for a WPF Image or window Icon, or $null if the asset is missing. #>
    param([string]$Name)
    $path = Join-Path $script:AssetsDir $Name
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    if ($Name -like '*.ico') { return [Windows.Media.Imaging.BitmapFrame]::Create((New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))), 'None', 'OnLoad') }   # every size of the .ico, so the taskbar and title bar get a sharp, full-size icon
    $img = New-Object Windows.Media.Imaging.BitmapImage
    $img.BeginInit()
    $img.StreamSource = New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))
    $img.CacheOption = 'OnLoad'
    $img.EndInit(); $img.Freeze()
    return $img
}

function Get-AppSetting {
    <# Settings from settings.json in the data folder, with the defaults for anything unset. #>
    $s = [ordered]@{
        Look = 'Light'
        SaveRoot = ''            # where driver sets are saved (Documents\Driver Extractor until chosen)
        SevenZip = ''            # a 7z.exe chosen by hand (found by itself when 7-Zip is installed)
        LastFolder = ''          # where installers were last picked from
    }
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $j = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) { if ($s.Contains($p.Name)) { $s[$p.Name] = [string]$p.Value } }
        } catch { Write-AppLog "settings.json couldn't be read: $($_.Exception.Message)" }
    }
    return $s
}

function Save-AppSetting {
    try { [pscustomobject]$script:Settings | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8 }
    catch { Write-AppLog "settings.json couldn't be saved: $($_.Exception.Message)" }
}

# ---------------------------------------------------------------------------
#  Look: Light, Dark or System (follow Windows). Used from the next start.
# ---------------------------------------------------------------------------
$script:Settings = Get-AppSetting
function Test-DarkLook {
    switch ($script:Settings.Look) {
        'Dark' { return $true }
        'System' {
            try { return ([int](Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0) }
            catch { return $false }   # no Windows look setting to read: use the light look
        }
        default { return $false }
    }
}
$script:Dark = Test-DarkLook
$script:Palette = if ($script:Dark) {
    @{ Page = '#101615'; Card = '#17201F'; Line = '#293634'; ScrollThumb = '#2E3D3B'; Ink = '#E3EEEC'; Soft = '#95A9A6'; Accent = '#34A59D'; AccentInk = '#FFFFFF'
       Field = '#0E1413'; Hover = '#1E2B29'; Select = '#173B38'; Good = '#4CC38A'; Warn = '#E8A93E'; Bad = '#F07178'; Gold = '#F2B33D'; Band = '#141C1B' }
} else {
    @{ Page = '#F2F6F6'; Card = '#FFFFFF'; Line = '#D5E0DF'; ScrollThumb = '#7F908E'; Ink = '#182523'; Soft = '#53655F'; Accent = '#1F7A75'; AccentInk = '#FFFFFF'
       Field = '#FFFFFF'; Hover = '#EAF4F3'; Select = '#D2EAE7'; Good = '#1E8A57'; Warn = '#9A5B00'; Bad = '#B3261E'; Gold = '#B7791F'; Band = '#E7F0EF' }
}
$script:BrushConv = New-Object Windows.Media.BrushConverter
function Get-Brush([string]$Key) { return $script:BrushConv.ConvertFromString($script:Palette[$Key]) }

function Set-TitleBar([Windows.Window]$Window) {
    <# A dark title bar in the dark look (Windows 10 20H1 and later; older Windows ignores it). #>
    if (-not $script:Dark) { return }
    try {
        if (-not ('DeDwm' -as [type])) { Add-Type -Namespace '' -Name 'DeDwm' -MemberDefinition '[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr h, int a, ref int v, int s);' }
        $h = (New-Object Windows.Interop.WindowInteropHelper $Window).EnsureHandle()
        $on = 1; [void][DeDwm]::DwmSetWindowAttribute($h, 20, [ref]$on, 4)
    } catch { Write-Verbose 'no dark title bar' }
}

function Expand-Xaml([string]$Xaml) {
    <# Puts the look's colours into a window's XAML ({Page}, {Ink} ...). #>
    foreach ($k in $script:Palette.Keys) { $Xaml = $Xaml.Replace("{$k}", $script:Palette[$k]) }
    return $Xaml
}

function New-XamlWindow {
    param([Parameter(Mandatory)][string]$Xaml, [Windows.Window]$Owner)
    $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml](Expand-Xaml $Xaml))))
    if ($Owner) { $w.Owner = $Owner; $w.Icon = $Owner.Icon }
    $w.Add_SourceInitialized({ Set-TitleBar $this })
    return $w
}

# Shared styles: rounded buttons (normal and accent), slim scroll bars, text boxes, tick boxes,
# drop-down lists and list rows.
$script:Styles = @'
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="Padding" Value="14,6"/><Setter Property="Margin" Value="0,0,8,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Background" Value="{Select}"/><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Accent" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="{Accent}"/><Setter Property="Foreground" Value="{AccentInk}"/><Setter Property="BorderBrush" Value="{Accent}"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderThickness="0" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.88"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Opacity" Value="0.7"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.45"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Small" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Padding" Value="9,4"/><Setter Property="Margin" Value="0,0,6,0"/><Setter Property="FontSize" Value="13"/>
    </Style>
    <Style x:Key="Icon" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Padding" Value="8,5"/><Setter Property="Margin" Value="0,0,4,0"/><Setter Property="FontFamily" Value="Segoe MDL2 Assets"/><Setter Property="FontSize" Value="13"/>
    </Style>
    <Style x:Key="BuThumb" TargetType="Thumb">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Thumb">
        <Border x:Name="T" CornerRadius="4" Background="{ScrollThumb}"/>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="T" Property="Background" Value="{Soft}"/></Trigger>
          <Trigger Property="IsDragging" Value="True"><Setter TargetName="T" Property="Background" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="BuPage" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/><Setter Property="IsTabStop" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Background" Value="Transparent"/>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Vertical">
          <Setter Property="Width" Value="12"/><Setter Property="MinWidth" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True" Width="6" HorizontalAlignment="Center" Margin="0,3">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageUpCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageDownCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Width" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Height" Value="12"/><Setter Property="MinHeight" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" Height="6" VerticalAlignment="Center" Margin="3,0">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageLeftCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageRightCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Height" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="{Field}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="CaretBrush" Value="{Ink}"/><Setter Property="Padding" Value="8,0"/><Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="TextBox">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
          <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Margin" Value="0,8,0,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CheckBox">
        <StackPanel Orientation="Horizontal" Background="Transparent">
          <Border x:Name="Box" Width="18" Height="18" CornerRadius="4" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" VerticalAlignment="Center">
            <TextBlock x:Name="Tick" Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="11" Foreground="{AccentInk}" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="10,0,0,0" VerticalAlignment="Center"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Box" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Box" Property="Background" Value="{Accent}"/><Setter TargetName="Box" Property="BorderBrush" Value="{Accent}"/>
            <Setter TargetName="Tick" Property="Visibility" Value="Visible"/>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="ComboToggle" TargetType="ToggleButton">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ToggleButton">
        <Border x:Name="B" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6">
          <TextBlock Text="&#xE70D;" FontFamily="Segoe MDL2 Assets" FontSize="10" Foreground="{Soft}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Height" Value="32"/><Setter Property="Cursor" Value="Hand"/><Setter Property="Margin" Value="0,4,0,0"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBox">
        <Grid>
          <ToggleButton Style="{StaticResource ComboToggle}" Focusable="False" ClickMode="Press"
                        IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}"/>
          <ContentPresenter Content="{TemplateBinding SelectionBoxItem}" Margin="10,0,32,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
          <Popup IsOpen="{TemplateBinding IsDropDownOpen}" Placement="Bottom" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
            <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Padding="4" Margin="0,4,0,0"
                    MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
              <ScrollViewer MaxHeight="360" VerticalScrollBarVisibility="Auto"><ItemsPresenter/></ScrollViewer>
            </Border>
          </Popup>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="10,7" CornerRadius="4"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ListBoxItem">
      <Setter Property="Padding" Value="0"/><Setter Property="HorizontalContentAlignment" Value="Stretch"/><Setter Property="Foreground" Value="{Ink}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="10,7" CornerRadius="6" Margin="0,0,0,2"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ContextMenu">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ContextMenu">
        <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Padding="4"><StackPanel IsItemsHost="True"/></Border>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="MenuItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="MenuItem">
        <Border x:Name="B" Background="Transparent" Padding="12,7" CornerRadius="4"><ContentPresenter ContentSource="Header"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Head" TargetType="TextBlock">
      <Setter Property="FontSize" Value="15"/><Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="Label" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{Soft}"/><Setter Property="Margin" Value="0,10,0,4"/>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/><Setter Property="BorderThickness" Value="1"/><Setter Property="CornerRadius" Value="8"/>
    </Style>
    <!-- The date calendar, in the app's own look (Windows' one stays light in the dark look) -->
    <Style x:Key="CalNav" TargetType="Button">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/><Setter Property="Focusable" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="Transparent" CornerRadius="4" Padding="8,5"><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.4"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="CalDay" TargetType="CalendarDayButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CalendarDayButton">
        <Border x:Name="B" Background="Transparent" BorderBrush="Transparent" BorderThickness="1" CornerRadius="4" Margin="1" MinWidth="32" MinHeight="30">
          <TextBlock x:Name="T" Text="{TemplateBinding Content}" Foreground="{Ink}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsInactive" Value="True"><Setter TargetName="T" Property="Foreground" Value="{Soft}"/><Setter TargetName="T" Property="Opacity" Value="0.55"/></Trigger>
          <Trigger Property="IsToday" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Accent}"/><Setter TargetName="T" Property="Foreground" Value="{AccentInk}"/><Setter TargetName="T" Property="Opacity" Value="1"/></Trigger>
          <Trigger Property="IsBlackedOut" Value="True"><Setter TargetName="T" Property="Opacity" Value="0.3"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="CalMonth" TargetType="CalendarButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CalendarButton">
        <Border x:Name="B" Background="Transparent" CornerRadius="4" Margin="2" MinWidth="54" MinHeight="44">
          <TextBlock x:Name="T" Text="{TemplateBinding Content}" Foreground="{Ink}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsInactive" Value="True"><Setter TargetName="T" Property="Foreground" Value="{Soft}"/></Trigger>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="HasSelectedDays" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="CalItem" TargetType="CalendarItem">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CalendarItem">
        <ControlTemplate.Resources>
          <DataTemplate x:Key="{x:Static CalendarItem.DayTitleTemplateResourceKey}">
            <TextBlock Text="{Binding}" Foreground="{Soft}" FontSize="12" HorizontalAlignment="Center" Margin="0,4,0,4"/>
          </DataTemplate>
        </ControlTemplate.Resources>
        <Grid x:Name="PART_Root">
          <StackPanel>
            <DockPanel Margin="0,0,0,4">
              <Button x:Name="PART_PreviousButton" DockPanel.Dock="Left" Style="{StaticResource CalNav}" Content="&#xE76B;" FontFamily="Segoe MDL2 Assets" FontSize="11"/>
              <Button x:Name="PART_NextButton" DockPanel.Dock="Right" Style="{StaticResource CalNav}" Content="&#xE76C;" FontFamily="Segoe MDL2 Assets" FontSize="11"/>
              <Button x:Name="PART_HeaderButton" Style="{StaticResource CalNav}" FontWeight="SemiBold"/>
            </DockPanel>
            <Grid>
            <Grid x:Name="PART_MonthView" Visibility="Visible">
              <Grid.RowDefinitions><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/></Grid.RowDefinitions>
              <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
            </Grid>
            <Grid x:Name="PART_YearView" Visibility="Hidden">
              <Grid.RowDefinitions><RowDefinition/><RowDefinition/><RowDefinition/></Grid.RowDefinitions>
              <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
            </Grid>
            </Grid>
          </StackPanel>
          <Rectangle x:Name="PART_DisabledVisual" Visibility="Collapsed"/>
        </Grid>
        <ControlTemplate.Triggers>
          <DataTrigger Binding="{Binding DisplayMode, RelativeSource={RelativeSource FindAncestor, AncestorType={x:Type Calendar}}}" Value="Year">
            <Setter TargetName="PART_MonthView" Property="Visibility" Value="Collapsed"/><Setter TargetName="PART_YearView" Property="Visibility" Value="Visible"/>
          </DataTrigger>
          <DataTrigger Binding="{Binding DisplayMode, RelativeSource={RelativeSource FindAncestor, AncestorType={x:Type Calendar}}}" Value="Decade">
            <Setter TargetName="PART_MonthView" Property="Visibility" Value="Collapsed"/><Setter TargetName="PART_YearView" Property="Visibility" Value="Visible"/>
          </DataTrigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="Calendar">
      <Setter Property="CalendarItemStyle" Value="{StaticResource CalItem}"/>
      <Setter Property="CalendarDayButtonStyle" Value="{StaticResource CalDay}"/>
      <Setter Property="CalendarButtonStyle" Value="{StaticResource CalMonth}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Calendar">
        <StackPanel x:Name="PART_Root" Margin="4"><CalendarItem x:Name="PART_CalendarItem" Style="{TemplateBinding CalendarItemStyle}"/></StackPanel>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
'@

#region MESSAGES
# ---------------------------------------------------------------------------
#  Messages and questions in the app's own look (not Windows' grey MessageBox)
# ---------------------------------------------------------------------------
$script:MessageXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="Height" Width="500" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="22,18,22,16">
    <TextBlock x:Name="MsgText" TextWrapping="Wrap" LineHeight="21"/>
    <TextBox x:Name="MsgInput" Height="34" Margin="0,12,0,0" Visibility="Collapsed"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
      <Button x:Name="MsgYes" Style="{StaticResource Accent}" MinWidth="84" IsDefault="True"/>
      <Button x:Name="MsgNo" MinWidth="84" Margin="0" IsCancel="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@.Replace('STYLES', $script:Styles)

function Show-AppMessage {
    <# A message, or a question (with -NoText: $true for the first button). #>
    param([Parameter(Mandatory)][string]$Text, [string]$Title = $script:AppName, [string]$YesText = 'OK', [string]$NoText,
          [Windows.Window]$Owner = $script:Window)
    $w = New-XamlWindow $script:MessageXaml $Owner
    $w.Title = $Title
    $w.FindName('MsgText').Text = $Text
    $yes = $w.FindName('MsgYes'); $no = $w.FindName('MsgNo')
    $yes.Content = $YesText
    if ($NoText) { $no.Content = $NoText } else { $no.Visibility = 'Collapsed'; $yes.Margin = '0'; $yes.IsCancel = $true }
    $script:MsgAnswer = $false
    $yes.Add_Click({ $script:MsgAnswer = $true; $w.Close() })
    $no.Add_Click({ $w.Close() })
    [void]$w.ShowDialog()
    return $script:MsgAnswer
}

function Read-AppText {
    <# Asks for a line of text. Returns it, or $null when cancelled. #>
    param([string]$Text, [string]$Title = $script:AppName, [string]$Value = '', [string]$YesText = 'OK', [Windows.Window]$Owner = $script:Window)
    $w = New-XamlWindow $script:MessageXaml $Owner
    $w.Title = $Title
    $w.FindName('MsgText').Text = $Text
    $box = $w.FindName('MsgInput'); $box.Visibility = 'Visible'; $box.Text = $Value
    $yes = $w.FindName('MsgYes'); $no = $w.FindName('MsgNo')
    $yes.Content = $YesText; $no.Content = 'Cancel'
    $script:MsgAnswer = $null
    $yes.Add_Click({ $script:MsgAnswer = $box.Text; $w.Close() })
    $no.Add_Click({ $w.Close() })
    $w.Add_ContentRendered({ $box.Focus(); $box.SelectAll() })
    [void]$w.ShowDialog()
    return $script:MsgAnswer
}
#endregion MESSAGES

#region ABOUT-BOX
# ---------------------------------------------------------------------------
#  About box (house style): logo, name, version, the one-line description,
#  the copyright and MIT licence, the repo link and where settings live.
# ---------------------------------------------------------------------------
$script:AboutXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="WidthAndHeight" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="22" MaxWidth="440">
    <StackPanel Orientation="Horizontal">
      <Image x:Name="AboutLogo" Width="64" Height="64" Margin="0,0,16,0" RenderOptions.BitmapScalingMode="HighQuality"/>
      <StackPanel VerticalAlignment="Center">
        <TextBlock x:Name="AboutName" FontSize="20" FontWeight="SemiBold"/>
        <TextBlock x:Name="AboutVersion" Foreground="{Soft}"/>
      </StackPanel>
    </StackPanel>
    <TextBlock x:Name="AboutDescription" TextWrapping="Wrap" Margin="0,14,0,0"/>
    <TextBlock x:Name="AboutData" TextWrapping="Wrap" Margin="0,10,0,0" Foreground="{Soft}"/>
    <TextBlock Margin="0,10,0,0"><Hyperlink x:Name="AboutRepo" Foreground="{Accent}"><Run x:Name="AboutRepoText"/></Hyperlink></TextBlock>
    <TextBlock x:Name="AboutCopyright" Margin="0,4,0,0" Foreground="{Soft}"/>
    <Button x:Name="AboutClose" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,16,0,0" IsDefault="True" IsCancel="True"/>
  </StackPanel>
</Window>
'@.Replace('STYLES', $script:Styles)

function Show-About {
    param([Windows.Window]$Owner)
    $w = New-XamlWindow $script:AboutXaml $Owner
    $w.Title = "About $script:AppName"
    $w.FindName('AboutLogo').Source       = Get-AssetImage 'Driver-Extractor.png'
    $w.FindName('AboutName').Text         = $script:AppName
    $w.FindName('AboutVersion').Text      = "Version $script:AppVersion"
    $w.FindName('AboutDescription').Text  = $script:Description
    $w.FindName('AboutData').Text         = "Settings and data: $script:DataDir"
    $w.FindName('AboutRepoText').Text     = $script:RepoUrl
    $w.FindName('AboutRepo').NavigateUri  = [Uri]$script:RepoUrl
    $w.FindName('AboutRepo').Add_RequestNavigate({ param($s, $e) Start-Process $e.Uri.AbsoluteUri; $e.Handled = $true })
    $w.FindName('AboutCopyright').Text    = "$script:Copyright  ·  MIT licence"
    $w.FindName('AboutClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}
#endregion ABOUT-BOX

# ---------------------------------------------------------------------------
#  Help
# ---------------------------------------------------------------------------
$script:HelpText = @'
=== Getting started
## What it does
Driver Extractor takes the drivers out of driver installers (the .exe or .zip files from HP, Intel, Nvidia, Realtek and so on), and out of this PC, without running anything. Each driver is labelled with what it's for: "Network: Intel Ethernet Connection I219-V", "Sound: Realtek High Definition Audio". Saved drivers can be put on any PC with Windows' own tools, no installer needed.
## The three steps
1. On the left, add where to look: driver installers, a folder of them, and this PC's own drivers.
2. Press Find drivers. The installers are unpacked into a temporary folder and every driver in them is read and labelled.
3. Tick the drivers you want and press Save ticked drivers. They're saved as a set, ready to install again.
## Buttons on the left
- Add installers... picks one or more installer files (.exe, .zip, .cab, .msi, .7z).
- Add folder... adds a folder: the drivers in it, and the drivers inside any installers in it (and its subfolders). Nothing is written to that folder.
- Add this PC's drivers adds every driver on this PC that came from other companies (not part of Windows), copied out with Windows' DISM tool.
- Remove takes the picked line off the list; Remove all empties it.
- Find drivers unpacks and reads everything on the list.

=== Installers
## How installers are unpacked
- Most driver installers are packed files with a program on the front. 7-Zip opens them, the same as it opens a zip. Installers inside installers, cabs and Windows Installer (.msi) packages are opened too, a few levels deep.
- Nothing is ever run or installed. Unpacked files go in a temporary folder, which is emptied when the app closes.
- A few installers only unpack themselves while they run, so no drivers can be found in them. They're marked "No drivers found inside".
## 7-Zip
- Unpacking .exe installers needs 7-Zip (free, from 7-zip.org). The line above Find drivers says whether it was found.
- Get 7-Zip installs it with winget (Windows' own app installer) in a window of its own. Choose 7z.exe... uses a 7z.exe that is somewhere else.
- Without 7-Zip, folders, .zip and .cab files still work.

=== The drivers
## What the labels mean
Each driver is named after its kind and the first device it is for, from the driver's own .inf file:
- The kind comes from the driver's Windows class: Scanner, Network, Graphics, Sound, Bluetooth, Card reader, Chipset and system and so on.
- "(and 12 more)" means the driver is for other models too. Hover over a name to see them all.
- For this PC's own drivers, the device using the driver is shown when there is one.
## The line under each name
Who made it, its version and date, the .inf file, whether it's for 64-bit or 32-bit Windows, and which installer it came from.
## Not ticked at first
- "32-bit only" (or "ARM only"): it won't install on this PC's Windows.
- "N files missing": the .inf names files that weren't in the installer, so it may not install.
- The same driver found twice is listed once.
## Finding drivers
- Find a driver searches every word on a line; Clear (or Esc) empties it.
- The Kind list shows just one kind (only the network drivers, say).
- Tick all and Tick none do the drivers shown.

=== Saving and installing
## Printers are left out
Printers are best put on with the maker's full setup program, so printer drivers are never listed, and nor are the scanner and USB parts named after the same printer. A driver installer that holds a printer driver is copied whole into a Printer folder beside the sets when you save (Documents\Driver Extractor\Printer, say), ready to run on the new PC.

## Saving
1. Tick the drivers you want and press Save ticked drivers.
2. Give the set a name (the date is filled in).
3. The set is saved in the folder shown at the bottom (Documents\Driver Extractor at first; Change... picks another, such as a USB stick or NAS).
## What's in a set
- A "drivers" folder, with one folder per driver, named after it: the .inf, its catalog (.cat) and only the files the .inf asks for (no setup programs).
- drivers.csv, a list you can open in Excel, and drivers.json, the same list for programs to read.
- Install these drivers.cmd and How to install.txt.
## Installing them again
- Double-click Install these drivers.cmd in the set: Windows asks for permission, then every driver is added and installed on any device that matches.
- Or from an administrator Command Prompt: pnputil /add-driver "<the set>\drivers\*.inf" /subdirs /install
- Or in Device Manager: right-click the device, Update driver, Browse my computer, pick the set's "drivers" folder and tick Include subfolders.
- A driver whose device isn't plugged in is kept ready for when it is.

=== More
## This PC's drivers
Copying out this PC's drivers needs administrator rights, so Windows asks for permission once when Find drivers starts. They are the same drivers Driver Backup keeps, now labelled and saved in the same kind of set.
## Look
The Look button switches between Light, Dark and the same as Windows, from the next start.
## Opening Help
Press F1 (or the Help button) to open this Help.
'@

function Show-Help {
    <# Help, one page per topic (buttons along the top). -Topic opens a page, such as More. #>
    param([string]$Topic = 'Getting started', $Owner = $script:Window)
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1100" Height="880" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14.5" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Margin="24,18,24,16">
    <WrapPanel x:Name="HelpTabs" DockPanel.Dock="Top" Margin="0,0,0,14"/>
    <Button x:Name="HelpClose" DockPanel.Dock="Bottom" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,14,0,0" IsCancel="True" IsDefault="True"/>
    <Border BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="0,10,0,0">
      <ScrollViewer x:Name="HelpScroll" VerticalScrollBarVisibility="Auto"><StackPanel x:Name="HelpHost" Margin="0,0,14,0" MaxWidth="880" HorizontalAlignment="Left"/></ScrollViewer>
    </Border>
  </DockPanel>
</Window>
'@.Replace('STYLES', $script:Styles)
    $w = New-XamlWindow $x $Owner
    $w.Title = "$script:AppName Help"
    $pages = [ordered]@{}
    $name = ''
    foreach ($line in ($script:HelpText -split "`r?`n")) {
        if ($line -match '^=== (.+)$') { $name = $Matches[1]; $pages[$name] = New-Object System.Collections.Generic.List[string]; continue }
        if ($name) { $pages[$name].Add($line) }
    }
    $state = @{ Window = $w; Pages = $pages; Host = $w.FindName('HelpHost'); Scroll = $w.FindName('HelpScroll'); Tabs = $w.FindName('HelpTabs'); Buttons = @{} }
    $state.Show = {
        param($st, [string]$Page)
        $hostPanel = $st.Host
        $hostPanel.Children.Clear()
        foreach ($k in $st.Buttons.Keys) {
            $b = $st.Buttons[$k]
            if ($k -eq $Page) { $b.Style = $st.Window.FindResource('Accent') } else { $b.ClearValue([Windows.FrameworkElement]::StyleProperty) }
        }
        $title = New-Object Windows.Controls.TextBlock
        $title.Text = $Page; $title.FontSize = 22; $title.FontWeight = 'SemiBold'; $title.Margin = '0,0,0,4'
        [void]$hostPanel.Children.Add($title)
        foreach ($line in $st.Pages[$Page]) {
            if (-not $line.Trim()) { continue }
            $tb = New-Object Windows.Controls.TextBlock
            $tb.TextWrapping = 'Wrap'; $tb.LineHeight = 22
            if ($line -match '^## (.+)$') {
                $tb.Text = $Matches[1]; $tb.FontWeight = 'SemiBold'; $tb.FontSize = 16; $tb.Foreground = Get-Brush 'Accent'; $tb.Margin = '0,16,0,6'
                [void]$hostPanel.Children.Add($tb); continue
            }
            $mark = ''
            if ($line -match '^(\d+)\. (.+)$') { $mark = "$($Matches[1])."; $line = $Matches[2] }
            elseif ($line -match '^- (.+)$') { $mark = [string][char]0x2022; $line = $Matches[1] }
            if ($mark) {
                $row = New-Object Windows.Controls.DockPanel
                $row.Margin = '6,2,0,4'
                $m = New-Object Windows.Controls.TextBlock
                $m.Text = $mark; $m.Width = 26; $m.Foreground = Get-Brush 'Accent'; $m.FontWeight = 'SemiBold'; $m.LineHeight = 22
                [Windows.Controls.DockPanel]::SetDock($m, 'Left')
                $tb.Text = $line
                [void]$row.Children.Add($m); [void]$row.Children.Add($tb)
                [void]$hostPanel.Children.Add($row); continue
            }
            $tb.Text = $line; $tb.Margin = '0,0,0,6'
            [void]$hostPanel.Children.Add($tb)
        }
        $st.Scroll.ScrollToTop()
    }
    foreach ($p in $pages.Keys) {
        $b = New-Object Windows.Controls.Button
        $b.Content = $p; $b.Margin = '0,0,8,8'; $b.MinWidth = 90; $b.Tag = @{ St = $state; Page = $p }
        $b.Add_Click({ & $this.Tag.St.Show $this.Tag.St $this.Tag.Page })
        $state.Buttons[$p] = $b
        [void]$state.Tabs.Children.Add($b)
    }
    if (-not $pages.Contains($Topic)) { $Topic = @($pages.Keys)[0] }
    & $state.Show $state $Topic
    $w.FindName('HelpClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}


#region ENGINE
# ---------------------------------------------------------------------------
#  The engine: unpacking installers and reading .inf files. It runs in the
#  window (for small things) and in a background PowerShell (for unpacking,
#  scanning and saving), so it is kept as text that both of them load.
# ---------------------------------------------------------------------------
# C# helper for the engine (types are shared with the background PowerShell, which runs in this same process).
if (-not ('DriverExtractor.Carver' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
namespace DriverExtractor {
    public static class Carver {
        // Finds cab files packed inside a program (WiX "Burn" bundles and some vendor installers
        // keep their drivers in one) and copies each out. Returns how many were copied.
        public static int ExportCabs(string file, string dest, int max) {
            int found = 0;
            using (FileStream fs = File.OpenRead(file)) {
                long len = fs.Length;
                byte[] buf = new byte[4 * 1024 * 1024];
                long pos = 0;
                System.Collections.ArrayList hits = new System.Collections.ArrayList();
                while (pos < len && hits.Count < max) {
                    fs.Seek(pos, SeekOrigin.Begin);
                    int n = fs.Read(buf, 0, buf.Length);
                    if (n < 36) break;
                    for (int i = 0; i <= n - 36; i++) {
                        if (buf[i] == 0x4D && buf[i + 1] == 0x53 && buf[i + 2] == 0x43 && buf[i + 3] == 0x46 &&
                            buf[i + 4] == 0 && buf[i + 5] == 0 && buf[i + 6] == 0 && buf[i + 7] == 0 &&
                            buf[i + 24] == 3 && buf[i + 25] == 1) {
                            long at = pos + i;
                            if (!hits.Contains(at)) hits.Add(at);
                        }
                    }
                    if (pos + n >= len) break;
                    pos += n - 36;
                }
                foreach (long at in hits) {
                    fs.Seek(at + 8, SeekOrigin.Begin);
                    byte[] sz = new byte[4];
                    fs.Read(sz, 0, 4);
                    long size = BitConverter.ToUInt32(sz, 0);
                    if (size < 64 || at + size > len) continue;
                    Directory.CreateDirectory(dest);
                    using (FileStream o = File.Create(Path.Combine(dest, "packed" + found + ".cab"))) {
                        fs.Seek(at, SeekOrigin.Begin);
                        long left = size;
                        byte[] chunk = new byte[1024 * 1024];
                        while (left > 0) {
                            int r = fs.Read(chunk, 0, (int)Math.Min(chunk.Length, left));
                            if (r <= 0) break;
                            o.Write(chunk, 0, r); left -= r;
                        }
                    }
                    found++;
                }
            }
            return found;
        }
    }
}
'@
}

$script:EngineCode = @'
$script:Is64 = [Environment]::Is64BitOperatingSystem

function Find-SevenZip([string]$Choice) {
    <# 7-Zip's command-line 7z.exe: the one chosen in Settings, then the usual places, then PATH. #>
    $list = @()
    if ($Choice) { $list += $Choice }
    if ($env:DRIVER_EXTRACTOR_7Z) { $list += $env:DRIVER_EXTRACTOR_7Z }
    foreach ($pf in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432) | Where-Object { $_ }) { $list += (Join-Path $pf '7-Zip\7z.exe') }
    $list += (Join-Path $env:LOCALAPPDATA 'Programs\7-Zip\7z.exe')
    foreach ($p in $list) { if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { return $p } }
    $cmd = Get-Command 7z.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return ''
}

function Get-DriverKind([string]$Class) {
    <# A plain name for a driver's Windows class ("Net" is Network, "MEDIA" is Sound ...). #>
    switch -Regex ($Class) {
        '^Display$' { return 'Graphics' }
        '^Net(Service|Trans|Client)?$' { return 'Network' }
        '^Bluetooth$' { return 'Bluetooth' }
        '^(MEDIA|AudioEndpoint|AudioProcessingObject)$' { return 'Sound' }
        '^(Printer|PrintQueue|PrinterUpgrade)$' { return 'Printer' }
        '^Image$' { return 'Scanner' }
        '^Camera$' { return 'Camera' }
        '^(USB|USBDevice)$' { return 'USB' }
        '^HIDClass$' { return 'Input device' }
        '^Keyboard$' { return 'Keyboard' }
        '^Mouse$' { return 'Mouse and touchpad' }
        '^System$' { return 'Chipset and system' }
        '^(SCSIAdapter|hdc|HDC|Volume|VolumeSnapshot|DiskDrive|CDROM)$' { return 'Storage' }
        '^(SDHost|MTD)$' { return 'Card reader' }
        '^Biometric$' { return 'Fingerprint reader' }
        '^SmartCardReader$' { return 'Smart card reader' }
        '^Monitor$' { return 'Monitor' }
        '^(Ports|MultiPortSerial)$' { return 'Ports' }
        '^Modem$' { return 'Modem' }
        '^Firmware$' { return 'Firmware' }
        '^Extension$' { return 'Extension' }
        '^SoftwareComponent$' { return 'Software component' }
        '^SoftwareDevice$' { return 'Software device' }
        '^Sensor$' { return 'Sensors' }
        '^Battery$' { return 'Battery' }
        '^SecurityDevices$' { return 'Security chip' }
        '^WPD$' { return 'Phone and media player' }
        '^(Processor)$' { return 'Processor' }
        '^$' { return 'Other' }
        default { return $Class }
    }
}

function Read-InfFile([string]$Path) {
    <# An .inf as sections: lower-case name -> list of lines (comments taken off, joined-up lines joined). #>
    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::Default)   # ANSI, or UTF-8/UTF-16 when the file starts with a byte-order mark
    $sections = @{}
    $current = $null
    $carry = ''
    foreach ($raw in ($text -split "`r?`n")) {
        # Take off a ; comment that isn't inside quotes.
        $line = ''; $inQ = $false
        foreach ($ch in $raw.ToCharArray()) {
            if ($ch -eq '"') { $inQ = -not $inQ }
            elseif ($ch -eq ';' -and -not $inQ) { break }
            $line += $ch
        }
        $line = $line.Trim()
        if ($line.EndsWith('\')) { $carry += $line.TrimEnd('\'); continue }
        if ($carry) { $line = $carry + $line; $carry = '' }
        if (-not $line) { continue }
        if ($line -match '^\[(.+)\]$') {
            $current = $Matches[1].Trim().ToLowerInvariant()
            if (-not $sections.ContainsKey($current)) { $sections[$current] = New-Object Collections.Generic.List[string] }
            continue
        }
        if ($null -ne $current) { $sections[$current].Add($line) }
    }
    return $sections
}

function Split-InfLine([string]$Line) {
    <# "key = a, b, c" -> @{ Key = 'key'; Values = @('a','b','c') } (quotes kept on values for now). #>
    $key = $null; $rest = $Line
    $inQ = $false
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $ch = $Line[$i]
        if ($ch -eq '"') { $inQ = -not $inQ }
        elseif ($ch -eq '=' -and -not $inQ) { $key = $Line.Substring(0, $i).Trim(); $rest = $Line.Substring($i + 1); break }
    }
    $vals = New-Object Collections.Generic.List[string]
    $cur = ''; $inQ = $false
    foreach ($ch in $rest.ToCharArray()) {
        if ($ch -eq '"') { $inQ = -not $inQ; $cur += $ch }
        elseif ($ch -eq ',' -and -not $inQ) { $vals.Add($cur.Trim()); $cur = '' }
        else { $cur += $ch }
    }
    $vals.Add($cur.Trim())
    return @{ Key = $key; Values = $vals }
}

function Get-InfStrings($Sections) {
    <# The [Strings] values: English (0409, 0809) first, then the plain [Strings] section. #>
    $strings = @{}
    $order = @('strings') + @($Sections.Keys | Where-Object { $_ -like 'strings.*' -and $_ -notmatch '\.(0409|0809)$' }) + @($Sections.Keys | Where-Object { $_ -match '^strings\.(0809|0409)$' })
    foreach ($s in $order) {
        if (-not $Sections.ContainsKey($s)) { continue }
        foreach ($l in $Sections[$s]) {
            $p = Split-InfLine $l
            if (-not $p.Key) { continue }
            $v = ($p.Values -join ',').Trim()
            if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) { $v = $v.Substring(1, $v.Length - 2) }
            $strings[$p.Key.Trim('"').ToLowerInvariant()] = $v.Replace('""', '"')
        }
    }
    return $strings
}

function Resolve-InfText([string]$Text, $Strings) {
    <# Puts the [Strings] values in for %tokens% and takes off quotes. #>
    if ($null -eq $Text) { return '' }
    $t = $Text.Trim()
    $t = [regex]::Replace($t, '%([^%]*)%', {
        param($m)
        $k = $m.Groups[1].Value
        if (-not $k) { return '%' }
        $v = $Strings[$k.ToLowerInvariant()]
        if ($null -ne $v) { return $v }
        return $k
    })
    if ($t.Length -ge 2 -and $t.StartsWith('"') -and $t.EndsWith('"')) { $t = $t.Substring(1, $t.Length - 2) }
    return $t.Replace('""', '"').Trim()
}

function Get-InfValue($Sections, [string]$Section, [string]$KeyPattern) {
    if (-not $Sections.ContainsKey($Section)) { return @() }
    $out = @()
    foreach ($l in $Sections[$Section]) {
        $p = Split-InfLine $l
        if ($p.Key -and $p.Key -match $KeyPattern) { $out += , $p }
    }
    return $out
}

function Test-ArchUsed([string]$Decoration) {
    <# Is a section decoration (.NTamd64, .NTx86 ...) used by this PC's Windows? Plain ones always are. #>
    $d = $Decoration.ToLowerInvariant()
    if ($d -notmatch 'amd64|x86|ia64|arm') { return $true }
    if ($script:Is64) { return ($d -match 'amd64') }
    return ($d -match 'x86')
}

function Get-InfInfo([string]$InfPath) {
    <# What a driver .inf is for (its kind, devices, maker, version) and which files it needs. $null if it isn't a driver. #>
    try { $sec = Read-InfFile $InfPath } catch { return $null }
    if (-not $sec.ContainsKey('version') -or -not $sec.ContainsKey('manufacturer')) { return $null }
    $str = Get-InfStrings $sec
    $ver = @{}
    foreach ($l in $sec['version']) { $p = Split-InfLine $l; if ($p.Key) { $ver[$p.Key.ToLowerInvariant()] = $p.Values } }
    $sig = if ($ver['signature']) { Resolve-InfText ($ver['signature'] -join ',') $str } else { '' }
    if ($sig -notmatch 'Windows NT|Chicago|Windows 95') { return $null }
    if (-not $ver['class'] -and -not $ver['classguid']) { return $null }
    $class = if ($ver['class']) { Resolve-InfText $ver['class'][0] $str } else { '' }
    $provider = if ($ver['provider']) { Resolve-InfText ($ver['provider'] -join ',') $str } else { '' }
    $version = ''; $date = ''
    $dv = @($ver.Keys | Where-Object { $_ -like 'driverver*' } | Sort-Object)
    if ($dv.Count) {
        $vals = $ver[$dv[0]]
        $d = Resolve-InfText $vals[0] $str
        if ($d -match '^(\d{1,2})/(\d{1,2})/(\d{4})$') { try { $date = (New-Object DateTime ([int]$Matches[3]), ([int]$Matches[1]), ([int]$Matches[2])).ToString('yyyy-MM-dd') } catch { $date = '' } }
        if ($vals.Count -gt 1) { $version = Resolve-InfText $vals[1] $str }
    }
    $catalogs = @($ver.Keys | Where-Object { $_ -like 'catalogfile*' } | ForEach-Object { Resolve-InfText $ver[$_][0] $str } | Where-Object { $_ } | Select-Object -Unique)

    # Devices: the [Manufacturer] lines name the model sections, with decorations (.NTamd64 ...).
    $models = New-Object Collections.Generic.List[string]
    $hasAmd64 = $false; $hasX86 = $false; $hasArm = $false; $plain = $false
    foreach ($l in $sec['manufacturer']) {
        $p = Split-InfLine $l
        if (-not $p.Values.Count) { continue }
        $base = (Resolve-InfText $p.Values[0] $str).ToLowerInvariant()
        if (-not $base) { $base = (Resolve-InfText $p.Key $str).ToLowerInvariant() }
        $decos = @($p.Values | Select-Object -Skip 1 | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (-not $decos.Count) { $plain = $true }
        foreach ($d in $decos) {
            if ($d -match 'amd64') { $hasAmd64 = $true } elseif ($d -match 'arm') { $hasArm = $true } elseif ($d -match 'x86|^nt$|^nt\.') { $hasX86 = $true } else { $plain = $true }
        }
        $names = @($base) + @($decos | ForEach-Object { "$base.$($_.ToLowerInvariant())" })
        foreach ($n in $names) {
            if (-not $sec.ContainsKey($n)) { continue }
            foreach ($ml in $sec[$n]) {
                $mp = Split-InfLine $ml
                if (-not $mp.Key) { continue }
                $desc = Resolve-InfText $mp.Key $str
                if ($desc -and -not ($models | Where-Object { $_ -eq $desc })) { $models.Add($desc) }
            }
        }
    }
    $bits = if ($hasAmd64 -and ($hasX86 -or $plain)) { '64-bit and 32-bit' } elseif ($hasAmd64) { '64-bit' } elseif ($hasArm -and -not ($hasX86 -or $plain)) { 'ARM only' } else { '32-bit only' }
    $fits = if ($script:Is64) { $hasAmd64 } else { $hasX86 -or $plain }

    # Files: [SourceDisksNames] says where each disk's files are (relative to the .inf), [SourceDisksFiles] lists them.
    $dir = Split-Path -Parent $InfPath
    $disks = @{}; $cabs = @{}
    foreach ($s in @($sec.Keys | Where-Object { $_ -like 'sourcedisksnames*' })) {
        foreach ($l in $sec[$s]) {
            $p = Split-InfLine $l
            if (-not $p.Key) { continue }
            $path = if ($p.Values.Count -ge 4) { Resolve-InfText $p.Values[3] $str } else { '' }
            $tag = if ($p.Values.Count -ge 2) { Resolve-InfText $p.Values[1] $str } else { '' }
            $disks[$p.Key.Trim()] = $path.Trim().Trim('\')
            # A disk whose "tag file" is a cab keeps its files packed in that cab (Windows unpacks them when it installs).
            if ($tag -like '*.cab') { $cabs[$p.Key.Trim()] = (@($path.Trim().Trim('\'), $tag.Trim('\')) | Where-Object { $_ }) -join '\' }
        }
    }
    $files = New-Object Collections.Generic.List[string]
    $missing = New-Object Collections.Generic.List[string]
    $fileSections = @($sec.Keys | Where-Object { $_ -like 'sourcedisksfiles*' })
    # With a section for this PC's kind of Windows (.amd64), the plain one usually lists the other kind's files: those may be absent.
    $archSection = @($fileSections | Where-Object { $_ -ne 'sourcedisksfiles' -and (Test-ArchUsed ($_ -replace '^sourcedisksfiles\.?', '')) }).Count -gt 0
    foreach ($s in $fileSections) {
        $deco = $s -replace '^sourcedisksfiles\.?', ''
        $used = (Test-ArchUsed $deco) -and -not ($archSection -and -not $deco)
        foreach ($l in $sec[$s]) {
            $p = Split-InfLine $l
            $name = if ($p.Key) { Resolve-InfText $p.Key $str } else { Resolve-InfText $p.Values[0] $str }
            if (-not $name) { continue }
            $diskId = if ($p.Key -and $p.Values.Count) { $p.Values[0].Trim() } else { '' }
            $sub = if ($p.Key -and $p.Values.Count -ge 2) { (Resolve-InfText $p.Values[1] $str).Trim('\') } else { '' }
            $rel = @($disks[$diskId], $sub, $name) | Where-Object { $_ }
            $relPath = $rel -join '\'
            if ($relPath -match '(^|\\)\.\.(\\|$)') { if ($used) { $missing.Add($relPath) }; continue }   # outside the driver's folder: can't be kept with it
            # Files can also be kept compressed, with the last letter of the name made "_" (nvlddmkm.sy_).
            $packedPath = if ($relPath.Length -gt 1) { $relPath.Substring(0, $relPath.Length - 1) + '_' } else { $relPath }
            if (Test-Path -LiteralPath (Join-Path $dir $relPath) -PathType Leaf) { if (-not $files.Contains($relPath)) { $files.Add($relPath) } }
            elseif (Test-Path -LiteralPath (Join-Path $dir $packedPath) -PathType Leaf) { if (-not $files.Contains($packedPath)) { $files.Add($packedPath) } }
            elseif ($cabs[$diskId] -and (Test-Path -LiteralPath (Join-Path $dir $cabs[$diskId]) -PathType Leaf)) { if (-not $files.Contains($cabs[$diskId])) { $files.Add($cabs[$diskId]) } }
            elseif ($used -and -not $missing.Contains($relPath)) { $missing.Add($relPath) }
        }
    }
    foreach ($c in $catalogs) { if ((Test-Path -LiteralPath (Join-Path $dir $c) -PathType Leaf) -and -not $files.Contains($c)) { $files.Add($c) } }
    $infName = Split-Path -Leaf $InfPath
    $files.Insert(0, $infName)
    # An .inf that copies files but lists none (rare, older drivers) keeps its whole folder.
    $copies = $false
    foreach ($k in $sec.Keys) { foreach ($l in $sec[$k]) { if ($l -match '^\s*CopyFiles\s*=') { $copies = $true; break } }; if ($copies) { break } }
    $whole = $copies -and -not $fileSections.Count

    $kind = Get-DriverKind $class
    $first = if ($models.Count) { $models[0] } elseif ($provider) { "$provider driver" } else { [IO.Path]::GetFileNameWithoutExtension($infName) }
    return [pscustomobject]@{
        InfPath = $InfPath; Inf = $infName; Class = $class; Kind = $kind; Provider = $provider; Version = $version; Date = $date
        Models = @($models); Main = $first; Bits = $bits; Fits = [bool]$fits; Files = @($files); Missing = @($missing); WholeFolder = [bool]$whole
        Hash = (Get-FileHash -LiteralPath $InfPath -Algorithm SHA1).Hash
    }
}

function Test-PeSectionsOnly([string]$Folder) {
    <# 7-Zip opened an exe as a plain program (its parts: .text, .rsrc ...), not as an archive. #>
    $top = @(Get-ChildItem -LiteralPath $Folder -Force -ErrorAction SilentlyContinue)
    if (-not $top.Count) { return $true }
    foreach ($t in $top) { if ($t.Name -notmatch '^(\.[a-z0-9_$]+|\[\d+\]|CERTIFICATE|\.rsrc|\.text|\.data|\.rdata|\.reloc|\.pdata|\.tls|\.idata|\.bss|\.CRT|\.gfids|\.00cfg|\.didat|\.sxdata|_RDATA|OVERLAY|DEBUG)$') { return $false } }
    return $true
}

function Get-ArchiveKind([string]$Path) {
    <# What's inside a file by its first bytes: cab, zip, 7z, rar, msi or '' . #>
    try {
        $fs = [IO.File]::OpenRead($Path)
        try { $b = New-Object byte[] 8; [void]$fs.Read($b, 0, 8) } finally { $fs.Dispose() }
    } catch { return '' }
    if ($b[0] -eq 0x4D -and $b[1] -eq 0x53 -and $b[2] -eq 0x43 -and $b[3] -eq 0x46) { return 'cab' }
    if ($b[0] -eq 0x50 -and $b[1] -eq 0x4B -and $b[2] -eq 3 -and $b[3] -eq 4) { return 'zip' }
    if ($b[0] -eq 0x37 -and $b[1] -eq 0x7A -and $b[2] -eq 0xBC -and $b[3] -eq 0xAF) { return '7z' }
    if ($b[0] -eq 0x52 -and $b[1] -eq 0x61 -and $b[2] -eq 0x72 -and $b[3] -eq 0x21) { return 'rar' }
    if ($b[0] -eq 0xD0 -and $b[1] -eq 0xCF -and $b[2] -eq 0x11 -and $b[3] -eq 0xE0) { return 'msi' }
    if ($b[0] -eq 0x4D -and $b[1] -eq 0x5A) { return 'exe' }
    return ''
}

function Expand-DriverPackage([string]$File, [string]$Dest, [string]$SevenZip) {
    <# Unpacks one installer or archive into $Dest. Returns '' when it worked, or why it didn't. Never runs the file. #>
    New-Item -ItemType Directory -Path $Dest -Force | Out-Null
    $kind = Get-ArchiveKind $File
    $ext = [IO.Path]::GetExtension($File).ToLowerInvariant()
    if ($kind -eq 'msi') {
        # An "administrative install" only unpacks the files (nothing is installed).
        $p = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\msiexec.exe') -ArgumentList @('/a', "`"$File`"", '/qn', "TARGETDIR=`"$Dest`"") -Wait -PassThru -WindowStyle Hidden
        Get-ChildItem -LiteralPath $Dest -File -Filter '*.msi' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue   # its own copy, left beside what it unpacked
        if ($p.ExitCode -eq 0 -and @(Get-ChildItem -LiteralPath $Dest -Recurse -File -ErrorAction SilentlyContinue).Count) { return '' }
        if (-not $SevenZip) { return "Windows Installer couldn't unpack it (code $($p.ExitCode))." }
    }
    if ($SevenZip) {
        $out = & $SevenZip x -y -bso0 -bsp0 '-p-' "-o$Dest" -- $File 2>&1 | Out-String
        $code = $LASTEXITCODE
        if ($kind -eq 'exe' -and -not @(Find-DriverInfs $Dest).Count) {
            # Cabs packed inside the program that 7-Zip doesn't see (WiX "Burn" bundles, such as Intel's): copied out to be unpacked next.
            try { [void][DriverExtractor.Carver]::ExportCabs($File, (Join-Path $Dest '~packed'), 20) } catch { Write-Verbose "No packed cabs: $($_.Exception.Message)" }
        }
        $got = @(Get-ChildItem -LiteralPath $Dest -Force -ErrorAction SilentlyContinue).Count
        if ($got -and $kind -eq 'exe' -and (Test-PeSectionsOnly $Dest)) {
            # Only the program's own parts: look in them for a packed cab, zip or 7z (some installers hide one there).
            $inner = @(Get-ChildItem -LiteralPath $Dest -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 4096 -and (Get-ArchiveKind $_.FullName) -match '^(cab|zip|7z|msi)$' })
            if ($inner.Count) { return '' }
            Remove-Item -LiteralPath $Dest -Recurse -Force -ErrorAction SilentlyContinue
            return 'It is a program 7-Zip can''t open (an installer of a kind that only unpacks itself when run).'
        }
        if ($got -and $code -le 1) { return '' }
        if ($got) { return '' }   # partly unpacked (a damaged part): what came out is still looked at
        $why = ($out -split "`r?`n" | Where-Object { $_ -match 'ERROR|Can not open|Wrong password|is not archive' } | Select-Object -First 1)
        return $(if ($why) { "7-Zip couldn't open it: $($why.Trim())" } else { "7-Zip couldn't open it (code $code)." })
    }
    switch ($kind) {
        'zip' { try { Expand-Archive -LiteralPath $File -DestinationPath $Dest -Force; return '' } catch { return "The zip couldn't be unpacked: $($_.Exception.Message)" } }
        'cab' {
            & (Join-Path $env:SystemRoot 'System32\expand.exe') -F:* $File $Dest 2>&1 | Out-Null
            if (@(Get-ChildItem -LiteralPath $Dest -Recurse -File -ErrorAction SilentlyContinue).Count) { return '' }
            return 'Windows couldn''t unpack the cab.'
        }
        default { return 'Needs 7-Zip (press Get 7-Zip).' }
    }
}

function Find-DriverInfs([string]$Folder) {
    @(Get-ChildItem -LiteralPath $Folder -Recurse -File -Filter '*.inf' -ErrorAction SilentlyContinue | Where-Object { $_.Extension -eq '.inf' })
}

function Expand-Nested([string]$Folder, [string]$SevenZip, [int]$Depth, $Sync, [bool]$TryPrograms) {
    <# Unpacks archives found inside an unpacked installer (cabs, zips, msi, and when no drivers were found yet, programs). #>
    if ($Depth -gt 6) { return }
    $n = 0
    $cands = @(Get-ChildItem -LiteralPath $Folder -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
        $_.FullName.Substring($Folder.Length) -notmatch '\\~x' -and $_.Length -gt 2048 -and $_.Length -lt 4GB -and (
            $_.Extension -match '^\.(cab|zip|7z|msi|rar)$' -or ($TryPrograms -and $_.Extension -eq '.exe' -and $_.Length -gt 200KB) -or
            ($_.Extension -notmatch '^\.(cab|zip|7z|msi|rar|exe|dll|sys|cat|inf)$' -and (Get-ArchiveKind $_.FullName) -match '^(cab|zip|7z|msi)$'))
    } | Select-Object -First 40)
    foreach ($c in $cands) {
        # A cab an .inf names as one of its "disks" stays packed: the driver uses it as it is.
        $dest = Join-Path $c.DirectoryName ("~x$n " + $c.BaseName)
        $n++
        if ($Sync) { $Sync.Status = "Unpacking $($c.Name) (inside) ..." }
        $why = Expand-DriverPackage $c.FullName $dest $SevenZip
        if (-not $why) { Expand-Nested $dest $SevenZip ($Depth + 1) $Sync $false }
    }
}
'@
. ([scriptblock]::Create($script:EngineCode))
#endregion ENGINE

#region WORK
# ---------------------------------------------------------------------------
#  Where to look, finding the drivers and saving them
# ---------------------------------------------------------------------------
$script:WorkRoot = Join-Path ([IO.Path]::GetTempPath()) 'Driver Extractor'
$script:WorkDir = Join-Path $script:WorkRoot ([Guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Sources = New-Object Collections.ObjectModel.ObservableCollection[object]
$script:Drivers = @()
$script:PcExport = $null      # this PC's drivers once DISM has copied them out (this session)
$script:Work = $null
$script:SevenZip = ''

function Get-SaveRoot {
    $f = [string]$script:Settings.SaveRoot
    if ($f) { return $f }
    return (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Driver Extractor')
}

function Get-SafeName([string]$Name, [int]$Max = 70) {
    $n = ($Name -replace '[\\/:*?"<>|]', '-' -replace '\s+', ' ').Trim().TrimEnd('.')
    if (-not $n) { $n = 'driver' }
    if ($n.Length -gt $Max) { $n = $n.Substring(0, $Max).Trim().TrimEnd('.') }
    return $n
}

function Get-ExcelText([string]$Text) {
    <# A CSV value Excel shows as typed (versions like 10.1 and dates stay text). #>
    if ($null -eq $Text) { return '' }
    if ($Text -match '^[\d\.\-/: ]+$' -or $Text -match '^[=+\-@]') { return '="' + $Text.Replace('"', '""') + '"' }
    return $Text
}

function Get-SizeText([long]$Bytes) {
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N0} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f [Math]::Max(1, $Bytes / 1KB)
}

function New-SourceItem([string]$Kind, [string]$Path) {
    $name = ''; $info = ''
    switch ($Kind) {
        'file' { $fi = Get-Item -LiteralPath $Path; $name = $fi.Name; $info = "Installer  ·  $(Get-SizeText $fi.Length)  ·  $($fi.DirectoryName)" }
        'folder' { $name = Split-Path -Leaf $Path; if (-not $name) { $name = $Path }; $info = "Folder  ·  $Path" }
        'pc' { $name = "This PC's drivers"; $info = "$env:COMPUTERNAME  ·  drivers from other companies, copied out with DISM (Windows asks for permission)" }
    }
    return [pscustomobject]@{ Kind = $Kind; Path = $Path; Name = $name; Info = $info; Status = ''; StatusBrush = (Get-Brush 'Soft') }
}

function Add-Source([string]$Kind, [string]$Path) {
    foreach ($s in $script:Sources) { if ($s.Kind -eq $Kind -and $s.Path -eq $Path) { Set-Status "$($s.Name) is on the list already."; return } }
    $script:Sources.Add((New-SourceItem $Kind $Path))
    Update-Buttons
}

function Add-Installers {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = 'Pick driver installers'
    $dlg.Filter = 'Driver installers (*.exe;*.zip;*.cab;*.msi;*.7z;*.rar)|*.exe;*.zip;*.cab;*.msi;*.7z;*.rar|All files (*.*)|*.*'
    $dlg.Multiselect = $true
    if ($script:Settings.LastFolder -and (Test-Path -LiteralPath $script:Settings.LastFolder)) { $dlg.InitialDirectory = $script:Settings.LastFolder }
    if (-not $dlg.ShowDialog($script:Window)) { return }
    foreach ($f in $dlg.FileNames) { Add-Source 'file' $f }
    $script:Settings.LastFolder = Split-Path -Parent $dlg.FileNames[0]; Save-AppSetting
    Set-Status "Added $($dlg.FileNames.Count) installer$(if ($dlg.FileNames.Count -ne 1) { 's' }). Press Find drivers when the list is ready."
}

function Add-SourceFolder {
    $dlg = New-Object HomeTools.FolderDialog
    $dlg.Description = 'Pick a folder of drivers or driver installers'
    if ($script:Settings.LastFolder) { $dlg.SelectedPath = $script:Settings.LastFolder }
    if ($dlg.ShowDialog($script:Window) -ne 'OK') { return }
    Add-Source 'folder' $dlg.SelectedPath
    $script:Settings.LastFolder = $dlg.SelectedPath; Save-AppSetting
}

function Update-SevenZip {
    $script:SevenZip = Find-SevenZip ([string]$script:Settings.SevenZip)
    $ui = $script:UI
    if ($script:SevenZip) {
        $ui.TxtSevenZip.Text = "7-Zip found: $script:SevenZip"
        $ui.TxtSevenZip.Foreground = Get-Brush 'Soft'
        $ui.BtnGet7z.Visibility = 'Collapsed'
    } else {
        $ui.TxtSevenZip.Text = '7-Zip isn''t installed: .exe installers can''t be unpacked without it (folders, .zip and .cab files still work).'
        $ui.TxtSevenZip.Foreground = Get-Brush 'Warn'
        $ui.BtnGet7z.Visibility = 'Visible'
    }
}

function Install-SevenZip {
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $winget) {
        if (Show-AppMessage 'winget (Windows'' app installer) isn''t on this PC. Open the 7-Zip website to download it?' 'Get 7-Zip' 'Open 7-zip.org' 'Cancel') { Start-Process 'https://www.7-zip.org/' }
        return
    }
    if (-not (Show-AppMessage "Install 7-Zip with winget?`n`nA window opens and shows it being installed (Windows may ask for permission). 7-Zip is free and open source." 'Get 7-Zip' 'Install' 'Cancel')) { return }
    $p = Start-Process -FilePath $winget.Source -ArgumentList @('install', '--id', '7zip.7zip', '--exact', '--source', 'winget') -PassThru
    Set-Busy $true 'Installing 7-Zip in its own window ...'
    $script:Work = @{ Kind = 'proc'; Proc = $p; Then = { Update-SevenZip; Set-Status $(if ($script:SevenZip) { '7-Zip is installed.' } else { '7-Zip wasn''t installed (see its window).' }) $(if ($script:SevenZip) { 'Good' } else { 'Warn' }) } }
    $script:WorkTimer.Start()
}

function Select-SevenZip {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = 'Where is 7z.exe?'
    $dlg.Filter = '7-Zip command line (7z.exe)|7z.exe|Programs (*.exe)|*.exe'
    if (-not $dlg.ShowDialog($script:Window)) { return }
    $script:Settings.SevenZip = $dlg.FileName; Save-AppSetting
    Update-SevenZip
}

# ---------------------------------------------------------------------------
#  Work in the background: unpacking, reading and saving run in a second
#  PowerShell so the window stays alive; a timer picks up what it says.
# ---------------------------------------------------------------------------
function Start-Work {
    param([string]$Body, $Data, [string]$Waiting, [scriptblock]$Then)
    $sync = [hashtable]::Synchronized(@{ Status = $Waiting; Result = $null; Cancel = $false })
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('data', $Data)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($script:EngineCode + "`n" + $Body)
    $handle = $ps.BeginInvoke()
    Set-Busy $true $Waiting
    $script:Work = @{ Kind = 'ps'; PS = $ps; Handle = $handle; Sync = $sync; Then = $Then }
    $script:WorkTimer.Start()
}

function Update-Work {
    $w = $script:Work
    if (-not $w) { $script:WorkTimer.Stop(); return }
    if ($w.Kind -eq 'proc') {
        if (-not $w.Proc.HasExited) { return }
        $script:WorkTimer.Stop(); $script:Work = $null; Set-Busy $false
        Invoke-Safely { & $w.Then $w.Proc.ExitCode }
        return
    }
    if ($w.Kind -eq 'elevated') {
        if (-not $w.Proc.HasExited) { return }
        $script:WorkTimer.Stop(); $script:Work = $null; Set-Busy $false
        Invoke-Safely { & $w.Then $w }
        return
    }
    if ($w.Sync.Status) { $script:UI.TxtStatus.Text = $w.Sync.Status; $script:UI.TxtStatus.Foreground = Get-Brush 'Soft' }
    if (-not $w.Handle.IsCompleted) { return }
    $script:WorkTimer.Stop(); $script:Work = $null
    $err = ''
    try { [void]$w.PS.EndInvoke($w.Handle) } catch { $err = $_.Exception.Message }
    foreach ($e in $w.PS.Streams.Error) { Write-AppLog "Background: $($e.Exception.Message) $($e.InvocationInfo.PositionMessage)" }
    $w.PS.Runspace.Close(); $w.PS.Dispose()
    Set-Busy $false
    if ($err) { Write-AppLog "Background stopped: $err"; [void](Show-AppMessage "Something went wrong:`n`n$err"); return }
    Invoke-Safely { & $w.Then $w.Sync }
}

function Set-Busy([bool]$On, [string]$Text) {
    $ui = $script:UI
    $ui.Progress.Visibility = if ($On) { 'Visible' } else { 'Hidden' }
    $ui.Progress.IsIndeterminate = $On
    foreach ($b in 'BtnAddFiles', 'BtnAddFolder', 'BtnAddPc', 'BtnRemove', 'BtnRemoveAll', 'BtnFind', 'BtnSave', 'BtnChangeRoot', 'BtnGet7z', 'BtnChoose7z') { $ui[$b].IsEnabled = -not $On }
    $ui.BtnStop.Visibility = if ($On -and $script:Work -and $script:Work.Kind -eq 'ps') { 'Visible' } else { 'Collapsed' }
    if ($On -and $Text) { Set-Status $Text }
    if (-not $On) { Update-Buttons }
}

# ---------------------------------------------------------------------------
#  This PC's drivers: DISM copies them out (needs administrator rights, so one
#  permission prompt), and Get-WindowsDriver says which oemNN.inf each one is.
# ---------------------------------------------------------------------------
function Start-PcExport([scriptblock]$Then) {
    $dir = Join-Path $script:WorkDir 'this-pc'
    if ($env:DRIVER_EXTRACTOR_FAKE_PC) {
        # Test mode: a made-up export (export\ and map.json), never this PC's real drivers.
        & $Then @{ Export = (Join-Path $env:DRIVER_EXTRACTOR_FAKE_PC 'export'); Map = (Join-Path $env:DRIVER_EXTRACTOR_FAKE_PC 'map.json'); Code = 0; Text = 'test' }
        return
    }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $export = Join-Path $dir 'export'
    $map = Join-Path $dir 'map.json'
    $result = Join-Path $dir 'result.json'
    $q = { param($s) $s.Replace("'", "''") }
    $worker = @"
`$ErrorActionPreference = 'Continue'
New-Item -ItemType Directory -Path '$(& $q $export)' -Force | Out-Null
`$text = (& "`$env:SystemRoot\System32\dism.exe" /English /Online /Export-Driver "/Destination:$export" 2>&1 | Out-String)
`$code = `$LASTEXITCODE
try { Get-WindowsDriver -Online -ErrorAction Stop | Select-Object Driver, OriginalFileName, ClassName, ProviderName, Version, @{ n = 'Date'; e = { if (`$_.Date) { `$_.Date.ToString('yyyy-MM-dd') } } } | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath '$(& $q $map)' -Encoding UTF8 } catch { `$text += "`nGet-WindowsDriver: `$(`$_.Exception.Message)" }
[pscustomobject]@{ Code = `$code; Text = `$text.Trim() } | ConvertTo-Json | Set-Content -LiteralPath '$(& $q $result)' -Encoding UTF8
"@
    $workerFile = Join-Path $dir 'worker.ps1'
    Set-Content -LiteralPath $workerFile -Value $worker -Encoding UTF8
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    try {
        $proc = Start-Process -FilePath $ps -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$workerFile`"" -Verb RunAs -WindowStyle Hidden -PassThru
    } catch {
        Set-Status 'This PC''s drivers were left out: Windows'' permission was not given.' 'Warn'
        & $Then $null
        return
    }
    $script:Work = @{ Kind = 'elevated'; Proc = $proc; Export = $export; Map = $map; Result = $result; Next = $Then; Then = {
        param($w)
        $r = $null
        if (Test-Path -LiteralPath $w.Result) { try { $r = Get-Content -LiteralPath $w.Result -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $r = $null } }
        if (-not $r) { Set-Status 'This PC''s drivers couldn''t be copied out (see the log).' 'Warn'; Write-AppLog 'DISM export: no result'; & $w.Next $null; return }
        Write-AppLog "DISM export: code $($r.Code)"
        if ([int]$r.Code -ne 0) { Write-AppLog $r.Text; [void](Show-AppMessage "DISM couldn't copy this PC's drivers out (code $($r.Code)):`n`n$((($r.Text -split "`n") | Where-Object { $_.Trim() } | Select-Object -Last 3) -join "`n")") }
        & $w.Next @{ Export = $w.Export; Map = $w.Map; Code = [int]$r.Code; Text = $r.Text }
    } }
    Set-Busy $true 'Copying out this PC''s drivers with DISM (this takes a minute or two) ...'
    $script:WorkTimer.Start()
}

function Get-PcLabels($Export) {
    <# For this PC's drivers: export folder -> the oemNN.inf it is in Windows and the devices using it. #>
    $labels = @{}
    $devices = @{}
    try {
        foreach ($d in Get-CimInstance Win32_PnPSignedDriver -ErrorAction Stop) {
            if ($d.InfName -notlike 'oem*.inf' -or -not $d.DeviceName) { continue }
            $k = $d.InfName.ToLowerInvariant()
            if (-not $devices.ContainsKey($k)) { $devices[$k] = New-Object Collections.Generic.List[string] }
            if (-not $devices[$k].Contains($d.DeviceName)) { $devices[$k].Add($d.DeviceName) }
        }
    } catch { Write-AppLog "Device list unavailable: $($_.Exception.Message)" }
    if ($env:DRIVER_EXTRACTOR_FAKE_PC) { $devices = @{} }   # test mode: only the made-up devices in map.json
    $map = @()
    if ($Export.Map -and (Test-Path -LiteralPath $Export.Map)) { try { $map = @(Get-Content -LiteralPath $Export.Map -Raw -Encoding UTF8 | ConvertFrom-Json | ForEach-Object { $_ }) } catch { Write-AppLog "map.json couldn't be read: $($_.Exception.Message)" } }
    foreach ($m in $map) {
        if (-not $m.OriginalFileName) { continue }
        $leaf = (Split-Path -Leaf (Split-Path -Parent ([string]$m.OriginalFileName))).ToLowerInvariant()
        $oem = ([string]$m.Driver).ToLowerInvariant()
        $devs = @()
        if ($devices.ContainsKey($oem)) { $devs = @($devices[$oem]) }
        elseif ($m.Devices) { $devs = @($m.Devices) }
        $labels[$leaf] = @{ Oem = [string]$m.Driver; Devices = $devs }
        $labels["$((Split-Path -Leaf ([string]$m.OriginalFileName)).ToLowerInvariant())|$([string]$m.Version)"] = $labels[$leaf]
    }
    return $labels
}

# ---------------------------------------------------------------------------
#  Finding drivers
# ---------------------------------------------------------------------------
$script:FindBody = @'
$ErrorActionPreference = 'Continue'
$seven = $data.SevenZip
$found = New-Object Collections.Generic.List[object]
$byHash = @{}
$report = @{}
$n = 0
function Add-Found($Info, [string]$From, $Pc) {
    # The same driver twice: the same .inf file, or one with the same name, version and kind (the x64 and x86 copies of an installer, say).
    $same = "$($Info.Inf)|$($Info.Version)|$($Info.Class)|$($Info.Bits)".ToLowerInvariant()
    if (-not $byHash.ContainsKey($Info.Hash) -and $byHash.ContainsKey($same)) { $byHash[$Info.Hash] = $byHash[$same] }
    if ($byHash.ContainsKey($Info.Hash)) {
        $o = $byHash[$Info.Hash]
        if ($o.From -ne $From -and $o.AlsoIn -notcontains $From) { $o.AlsoIn += $From }
        # The same driver twice (a 32-bit and a 64-bit folder, say): the copy with all its files is kept.
        if ($o.Missing.Count -gt $Info.Missing.Count -or ($o.Missing.Count -eq $Info.Missing.Count -and $o.Files.Count -lt $Info.Files.Count)) { $o.InfPath = $Info.InfPath; $o.Files = $Info.Files; $o.Missing = $Info.Missing; $o.WholeFolder = $Info.WholeFolder }
        return $false
    }
    $Info | Add-Member -NotePropertyName From -NotePropertyValue $From
    $Info | Add-Member -NotePropertyName AlsoIn -NotePropertyValue @()
    $Info | Add-Member -NotePropertyName Pc -NotePropertyValue $Pc
    $Info | Add-Member -NotePropertyName Src -NotePropertyValue $script:curSrc
    $byHash[$Info.Hash] = $Info
    $byHash[$same] = $Info
    $found.Add($Info)
    return $true
}
$printers = 0
$curSrc = ''
$printerFiles = New-Object Collections.Generic.List[string]
$printerNames = New-Object Collections.Generic.List[string]
function Add-PrinterName($Info) { $m = ("$($Info.Main)" -replace '(?i)\s+series\s*$', '').Trim(); if ($m.Length -ge 6 -and -not $printerNames.Contains($m)) { $printerNames.Add($m) } }
function Read-Tree([string]$Folder, [string]$From, $Pc, [switch]$Installer) {
    <# Printer drivers are always left out: printers are put on with the maker's full setup program.
       From an installer that holds a printer driver, its other parts (scanner, USB) are left out too. #>
    $infos = @(foreach ($f in Find-DriverInfs $Folder) {
        if ($sync.Cancel) { break }
        Get-InfInfo $f.FullName
    }) | Where-Object { $_ }
    if ($Installer -and @($infos | Where-Object { $_.Kind -eq 'Printer' }).Count) { $script:printers += $infos.Count; return -1 }
    $c = 0
    foreach ($i in $infos) {
        if ($i.Kind -eq 'Printer') { $script:printers++; Add-PrinterName $i; continue }
        if (Add-Found $i $From $Pc) { $c++ }
    }
    return $c
}
function Open-Installer([string]$File, [string]$From) {
    <# Unpacks one installer into the work folder and reads its drivers. Returns @(count, why). #>
    $script:n++
    $dest = Join-Path $data.WorkDir ("{0} {1}" -f $script:n, ([IO.Path]::GetFileNameWithoutExtension($File) -replace '[^\w\-\. ]', '').Trim())
    if ($dest.Length -gt 120) { $dest = $dest.Substring(0, 120).Trim() }
    $sync.Status = "Unpacking $(Split-Path -Leaf $File) ..."
    $why = Expand-DriverPackage $File $dest $seven
    if ($why) { return @(0, $why) }
    $has = @(Find-DriverInfs $dest | Where-Object { Get-InfInfo $_.FullName }).Count
    Expand-Nested $dest $seven 1 $sync (-not $has)
    $sync.Status = "Reading the drivers in $(Split-Path -Leaf $File) ..."
    $c = Read-Tree $dest $From $null -Installer
    if ($c -lt 0) { $printerFiles.Add($File); return @(0, 'Printer installer: copied to the Printer folder when you save', $true) }
    return @($c, '')
}
foreach ($s in $data.Sources) {
    if ($sync.Cancel) { break }
    $curSrc = $s.Path
    switch ($s.Kind) {
        'file' {
            $r = Open-Installer $s.Path (Split-Path -Leaf $s.Path)
            $report[$s.Path] = @{ Count = $r[0]; Why = $r[1] }
        }
        'folder' {
            $before = $printers
            $sync.Status = "Reading $($s.Path) ..."
            $count = Read-Tree $s.Path (Split-Path -Leaf $s.Path) $null
            $whys = @()
            # Installers in the folder are unpacked in the work folder (never in the folder itself),
            # except where they sit beside drivers that are already unpacked.
            $inst = @(Get-ChildItem -LiteralPath $s.Path -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match '^\.(exe|zip|cab|msi|7z|rar)$' -and $_.Length -gt 100KB })
            foreach ($f in $inst) {
                if ($sync.Cancel) { break }
                if (@(Get-ChildItem -LiteralPath $f.DirectoryName -Filter '*.inf' -File -ErrorAction SilentlyContinue | Where-Object { Get-InfInfo $_.FullName }).Count) { continue }
                $r = Open-Installer $f.FullName $f.Name
                $count += $r[0]
                if ($r[1] -and -not $r[2]) { $whys += "$($f.Name): $($r[1])" }
            }
            # Programs in a folder that aren't installers (a setup menu, say) are only noted in the log.
            $report[$s.Path] = @{ Count = $count; Why = $(if (-not $count -and $printers -gt $before) { 'Printer drivers only: left out' } else { '' }); Log = ($whys -join "`n"); Installers = $inst.Count }
        }
        'pc' {
            if (-not $data.PcExport -or -not $data.PcExport.Export -or -not (Test-Path -LiteralPath $data.PcExport.Export)) { $report[$s.Path] = @{ Count = 0; Why = 'Not copied out (no permission, or DISM failed).' }; continue }
            $sync.Status = 'Reading this PC''s drivers ...'
            $count = 0
            foreach ($f in Find-DriverInfs $data.PcExport.Export) {
                $i = Get-InfInfo $f.FullName
                if (-not $i) { continue }
                $leaf = (Split-Path -Leaf $f.DirectoryName).ToLowerInvariant()
                $pc = $data.PcLabels[$leaf]
                if (-not $pc) { $pc = $data.PcLabels["$($i.Inf.ToLowerInvariant())|$($i.Version)"] }
                if (-not $pc) { $pc = @{ Oem = ''; Devices = @() } }
                if ($i.Kind -eq 'Printer') { $printers++; Add-PrinterName $i; continue }
                if (Add-Found $i 'This PC' $pc) { $count++ }
            }
            $report[$s.Path] = @{ Count = $count; Why = '' }
        }
    }
}
# A printer's other parts (its scanner and USB drivers, named after the same model) are left out with it.
$kept = @(foreach ($i in $found) {
    $names = @($i.Main) + @($i.Models)
    $hit = $false
    foreach ($p in $printerNames) { if (@($names | Where-Object { "$_".IndexOf($p, [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count) { $hit = $true; break } }
    if ($hit) { $printers++ } else { $i }
})
# Each place's count, after the printer parts are left out.
foreach ($key in @($report.Keys)) {
    if ($report[$key].Count -gt 0) {
        $report[$key].Count = @($kept | Where-Object { $_.Src -eq $key }).Count
        if (-not $report[$key].Count -and -not $report[$key].Why) { $report[$key].Why = 'Printer drivers only: left out' }
    }
}
$sync.Result = @{ Found = $kept; Report = $report; Printers = $printers; PrinterFiles = @($printerFiles | Select-Object -Unique) }
'@

function Start-Find {
    if (-not $script:Sources.Count) { Set-Status 'Add an installer, a folder or this PC''s drivers on the left first.' 'Warn'; return }
    $needs7z = @($script:Sources | Where-Object { $_.Kind -eq 'file' -and $_.Path -match '\.(exe|7z|rar)$' }).Count
    if ($needs7z -and -not $script:SevenZip) {
        if (-not (Show-AppMessage "$needs7z of the installers are .exe (or .7z) files, which need 7-Zip to be unpacked, and it isn't installed. Look anyway? (Press Get 7-Zip first to unpack them.)" 'Find drivers' 'Look anyway' 'Cancel')) { return }
    }
    $pc = @($script:Sources | Where-Object { $_.Kind -eq 'pc' })
    if ($pc.Count -and -not $script:PcExport) {
        Start-PcExport { param($Export) $script:PcExport = $Export; Start-FindWork }
        return
    }
    Start-FindWork
}

function Start-FindWork {
    # Each Find starts from empty work folders (the last one's unpacked files are thrown away).
    Get-ChildItem -LiteralPath $script:WorkDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'this-pc' } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $script:WorkDir -Force | Out-Null
    $labels = if ($script:PcExport) { Get-PcLabels $script:PcExport } else { @{} }
    $data = @{
        Sources = @($script:Sources | ForEach-Object { @{ Kind = $_.Kind; Path = $_.Path } })
        SevenZip = $script:SevenZip; WorkDir = $script:WorkDir; PcExport = $script:PcExport; PcLabels = $labels
    }
    foreach ($s in $script:Sources) { $s.Status = 'looking ...'; $s.StatusBrush = Get-Brush 'Soft' }
    $script:UI.LstSources.Items.Refresh()
    Start-Work $script:FindBody $data 'Unpacking and reading ...' { param($Sync) Complete-Find $Sync }
}

function Complete-Find($Sync) {
    $res = $Sync.Result
    if (-not $res) { Set-Status 'Stopped.' 'Warn'; foreach ($s in $script:Sources) { $s.Status = '' }; $script:UI.LstSources.Items.Refresh(); return }
    $script:PrinterFiles = @($res.PrinterFiles)
    $rows = foreach ($i in $res.Found) { New-DriverRow $i }
    $script:Drivers = @($rows | Sort-Object Kind, { -not $_.Fits }, Name)
    foreach ($s in $script:Sources) {
        $r = $res.Report[$s.Path]
        if (-not $r) { $s.Status = $(if ($Sync.Cancel) { 'stopped' } else { '' }); continue }
        if ($r.Count) { $s.Status = "$($r.Count) driver$(if ($r.Count -ne 1) { 's' })"; $s.StatusBrush = Get-Brush 'Good' }
        elseif ($r.Why) { $s.Status = $r.Why; $s.StatusBrush = Get-Brush 'Warn' }
        else { $s.Status = 'No drivers found inside'; $s.StatusBrush = Get-Brush 'Warn' }
        if ($r.Log) { Write-AppLog "Not opened in $($s.Path):`n$($r.Log)" }
    }
    $script:UI.LstSources.Items.Refresh()
    Update-KindList
    Show-Drivers
    $ticked = @($script:Drivers | Where-Object { $_.Use }).Count
    Write-AppLog "Find: $($script:Drivers.Count) drivers from $($script:Sources.Count) places"
    $left = $(if ($res.Printers) { " Printer drivers are left out$(if ($script:PrinterFiles.Count) { "; $($script:PrinterFiles.Count) printer installer$(if ($script:PrinterFiles.Count -ne 1) { 's are' } else { ' is' }) copied to the Printer folder when you save" })." } else { '' })
    if ($res.Printers) { Write-AppLog "Left out $($res.Printers) printer drivers" }
    if ($script:Drivers.Count) { Set-Status "Found $($script:Drivers.Count) driver$(if ($script:Drivers.Count -ne 1) { 's' }) ($ticked ticked).$left Tick the ones you want and press Save ticked drivers." 'Good' }
    elseif ($res.Printers) { Set-Status "Only printer drivers were found, and those are always left out (put printers on with the maker's setup program)." 'Warn' }
    else { Set-Status 'No drivers were found. The line beside each place on the left says why.' 'Warn' }
}

function New-DriverRow($I) {
    $devs = @()
    if ($I.Pc -and $I.Pc.Devices) { $devs = @($I.Pc.Devices | Where-Object { $_ }) }
    $main = if ($devs.Count) { $devs[0] } else { $I.Main }
    $others = @($I.Models | Where-Object { $_ -ne $main })
    if ($devs.Count -gt 1) { $others = @($devs | Select-Object -Skip 1) }
    $name = "$($I.Kind): $main" + $(if ($others.Count) { " (and $($others.Count) more)" } else { '' })
    $date = ''
    if ($I.Date) { try { $date = ([datetime]::ParseExact($I.Date, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)).ToString('d MMM yyyy') } catch { $date = $I.Date <# an odd date: shown as written #> } }
    $status = ''; $tone = 'Soft'; $use = $true
    if (-not $I.Fits) { $status = $I.Bits; $use = $false }
    elseif ($I.Missing.Count) { $status = "$($I.Missing.Count) file$(if ($I.Missing.Count -ne 1) { 's' }) missing"; $tone = 'Warn'; $use = $false }
    elseif ($I.Pc) { $status = $(if ($devs.Count) { 'in use' } else { 'not in use' }); $tone = $(if ($devs.Count) { 'Good' } else { 'Soft' }) }
    $from = if ($I.Pc) { "This PC$(if ($I.Pc.Oem) { " ($($I.Pc.Oem))" })" } else { $I.From }
    $all = @($main) + $others
    [pscustomobject]@{
        Use = $use; Name = $name; Main = $main; Kind = $I.Kind; Class = $I.Class; Provider = $I.Provider; Version = $I.Version; Date = $I.Date
        Inf = $I.Inf; InfPath = $I.InfPath; Files = $I.Files; Missing = $I.Missing; WholeFolder = $I.WholeFolder; Bits = $I.Bits; Fits = $I.Fits
        From = $from; AlsoIn = @($I.AlsoIn); Devices = ($devs -join '; '); Models = ($all -join "`n")
        Tip = ((@($all | Select-Object -First 25) -join "`n") + $(if ($all.Count -gt 25) { "`n... and $($all.Count - 25) more" } else { '' }) + $(if ($I.Missing.Count) { "`n`nMissing: " + (@($I.Missing | Select-Object -First 8) -join ', ') } else { '' }))
        Info = (@($I.Provider, ($I.Version + $(if ($date) { ", $date" } else { '' })), $I.Inf, $I.Bits, "from $from$(if ($I.AlsoIn.Count) { " (also in $($I.AlsoIn.Count) more)" })") | Where-Object { $_ }) -join '  ·  '
        Status = $status; StatusBrush = (Get-Brush $tone)
    }
}

# ---------------------------------------------------------------------------
#  Saving a set: drivers\<one folder per driver>, drivers.json (the same list
#  Driver Backup writes, so Driver Backup and Fresh Start can read it),
#  drivers.csv, Install these drivers.cmd and How to install.txt.
# ---------------------------------------------------------------------------
$script:SaveBody = @'
$ErrorActionPreference = 'Continue'
$done = New-Object Collections.Generic.List[object]
$k = 0
foreach ($d in $data.Items) {
    if ($sync.Cancel) { break }
    $k++
    $sync.Status = "Saving $k of $($data.Items.Count): $($d.Name) ..."
    $target = Join-Path $data.Dest ('drivers\' + $d.Folder)
    $src = Split-Path -Parent $d.InfPath
    $ok = $true; $why = ''
    try {
        New-Item -ItemType Directory -Path $target -Force | Out-Null
        if ($d.WholeFolder) {
            Copy-Item -Path (Join-Path $src '*') -Destination $target -Recurse -Force -ErrorAction Stop
        } else {
            foreach ($rel in $d.Files) {
                $to = Join-Path $target $rel
                $toDir = Split-Path -Parent $to
                if (-not (Test-Path -LiteralPath $toDir)) { New-Item -ItemType Directory -Path $toDir -Force | Out-Null }
                Copy-Item -LiteralPath (Join-Path $src $rel) -Destination $to -Force -ErrorAction Stop
            }
        }
    } catch { $ok = $false; $why = $_.Exception.Message; Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue }
    $done.Add(@{ Folder = $d.Folder; Saved = $ok; Why = $why })
}
# Printer installers go in a Printer folder beside the sets (printers are put on with the maker's setup).
$copied = New-Object Collections.Generic.List[string]
foreach ($p in @($data.PrinterFiles)) {
    if ($sync.Cancel -or -not $p) { break }
    try {
        New-Item -ItemType Directory -Path $data.PrinterDir -Force -ErrorAction Stop | Out-Null
        $to = Join-Path $data.PrinterDir (Split-Path -Leaf $p)
        $from = Get-Item -LiteralPath $p -ErrorAction Stop
        $sync.Status = "Copying $($from.Name) to the Printer folder ..."
        if (-not ((Test-Path -LiteralPath $to) -and (Get-Item -LiteralPath $to).Length -eq $from.Length)) { Copy-Item -LiteralPath $p -Destination $to -Force -ErrorAction Stop }
        $copied.Add($from.Name)
    } catch { $sync.PrinterWhy = "$(Split-Path -Leaf $p): $($_.Exception.Message)" }
}
$sync.PrinterCopied = $copied.ToArray()
$sync.Result = $done.ToArray()
'@

function Start-Save {
    $items = @($script:Drivers | Where-Object { $_.Use })
    if (-not $items.Count) { Set-Status 'Tick the drivers to save first.' 'Warn'; return }
    $onlyPc = -not @($items | Where-Object { $_.From -notlike 'This PC*' }).Count
    $default = if ($onlyPc) { "$env:COMPUTERNAME drivers $((Get-Date).ToString('dd.MM.yy'))" } else { "Drivers $((Get-Date).ToString('dd.MM.yy'))" }
    $kinds = @($items | ForEach-Object { $_.Kind } | Select-Object -Unique)
    if (-not $onlyPc -and $kinds.Count -eq 1) { $default = "$($kinds[0]) drivers $((Get-Date).ToString('dd.MM.yy'))" }
    $root = Get-SaveRoot
    $name = Read-AppText "Save $($items.Count) driver$(if ($items.Count -ne 1) { 's' }) as a set in $root.`n`nName of the set:" 'Save ticked drivers' $default 'Save'
    if ($null -eq $name) { return }
    $name = Get-SafeName $name 80
    try { New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop | Out-Null }
    catch { [void](Show-AppMessage "The folder $root can't be used:`n`n$($_.Exception.Message)`n`nChoose another with Change... at the bottom."); return }
    $dest = Join-Path $root $name
    $i = 2
    while (Test-Path -LiteralPath $dest) { $dest = Join-Path $root "$name ($i)"; $i++ }
    $used = @{}
    $plan = foreach ($d in $items) {
        $folder = Get-SafeName ("{0} - {1} {2}" -f $d.Kind, $d.Main, $d.Version).Trim()
        $base = $folder; $n = 2
        while ($used.ContainsKey($folder.ToLowerInvariant())) { $folder = "$base ($n)"; $n++ }
        $used[$folder.ToLowerInvariant()] = $true
        @{ Row = $d; Folder = $folder; Name = $d.Name; InfPath = $d.InfPath; Files = @($d.Files); WholeFolder = $d.WholeFolder }
    }
    $script:SavePlan = @{ Dest = $dest; Plan = @($plan) }
    $data = @{ Dest = $dest; PrinterDir = (Join-Path $root 'Printer'); PrinterFiles = @($script:PrinterFiles); Items = @($plan | ForEach-Object { @{ Folder = $_.Folder; Name = $_.Name; InfPath = $_.InfPath; Files = $_.Files; WholeFolder = $_.WholeFolder } }) }
    Start-Work $script:SaveBody $data "Saving $($items.Count) drivers to $dest ..." { param($Sync) Complete-Save $Sync }
}

function Complete-Save($Sync) {
    $plan = $script:SavePlan
    $results = @{}
    foreach ($r in @($Sync.Result)) { if ($r) { $results[$r.Folder] = $r } }
    $ok = 0; $failed = @()
    $manifest = foreach ($p in $plan.Plan) {
        $d = $p.Row
        $r = $results[$p.Folder]
        $saved = [bool]($r -and $r.Saved)
        if ($saved) { $ok++ } else { $failed += "$($d.Name): $(if ($r) { $r.Why } else { 'not saved (stopped)' })" }
        [pscustomobject]@{
            Name = $d.Name; Kind = $d.Kind; Devices = $(if ($d.Devices) { $d.Devices } else { $d.Main }); Inf = $d.Inf; Original = $d.Inf; Provider = $d.Provider; Class = $d.Class
            Version = $d.Version; Date = $d.Date; Bits = $d.Bits; From = $d.From; Folder = "drivers\$($p.Folder)"; Saved = $saved
        }
    }
    if (-not $ok) {
        Remove-Item -LiteralPath $plan.Dest -Recurse -Force -ErrorAction SilentlyContinue
        foreach ($f in $failed) { Write-AppLog "  not saved: $f" }
        [void](Show-AppMessage ("No drivers could be saved:`n`n" + (($failed | Select-Object -First 6) -join "`n")) 'Save')
        Set-Status 'Nothing was saved (see the log).' 'Warn'
        return
    }
    [pscustomobject]@{ App = $script:AppName; Version = $script:AppVersion; Computer = $env:COMPUTERNAME; Windows = [Environment]::OSVersion.VersionString; Made = (Get-Date).ToString('yyyy-MM-dd HH:mm'); Drivers = @($manifest) } |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $plan.Dest 'drivers.json') -Encoding UTF8
    $csv = @('Driver,Kind,Devices,Maker,Version,Date,Windows,Driver file,From,Folder,Saved') + @($manifest | ForEach-Object {
        (@($_.Name, $_.Kind, $_.Devices, $_.Provider, (Get-ExcelText $_.Version), (Get-ExcelText $_.Date), $_.Bits, $_.Inf, $_.From, $_.Folder, $(if ($_.Saved) { 'Yes' } else { 'No' })) |
            ForEach-Object { '"' + ([string]$_).Replace('"', '""') + '"' }) -join ','
    })
    [IO.File]::WriteAllLines((Join-Path $plan.Dest 'drivers.csv'), $csv, (New-Object Text.UTF8Encoding $true))
    $cmd = @'
@echo off
rem Installs every driver in this set (the "drivers" folder beside this file) with Windows' own pnputil.
rem Made by Driver Extractor. Windows asks for permission first (installing drivers needs administrator rights).
net session >nul 2>&1
if errorlevel 1 (
    powershell.exe -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)
echo Installing the drivers in "%~dp0drivers" ...
echo.
pnputil.exe /add-driver "%~dp0drivers\*.inf" /subdirs /install
echo.
echo Done. Drivers for devices that aren't plugged in are kept ready for when they are.
echo Some drivers need a restart before they're used.
pause
'@
    [IO.File]::WriteAllText((Join-Path $plan.Dest 'Install these drivers.cmd'), $cmd.Replace("`r`n", "`n").Replace("`n", "`r`n"), (New-Object Text.ASCIIEncoding))
    $list = ($manifest | Where-Object { $_.Saved } | ForEach-Object { "    $($_.Name)   ($($_.Provider) $($_.Version))" }) -join "`r`n"
    $howto = @"
Driver set "$(Split-Path -Leaf $plan.Dest)", saved $((Get-Date).ToString('d MMMM yyyy HH:mm')) by $script:AppName $script:AppVersion.
$ok driver$(if ($ok -ne 1) { 's' }), each in its own folder under "drivers":
$list

TO INSTALL THEM
Double-click "Install these drivers.cmd" in this folder. Windows asks for permission, then each driver is added and installed on any device that matches (one whose device isn't plugged in is kept ready for when it is).

Or from an administrator PowerShell or Command Prompt:
    pnputil /add-driver "$($plan.Dest)\drivers\*.inf" /subdirs /install
(If this set has been moved, for example to a USB stick, use its new place instead.)

Or in Device Manager: right-click the device, Update driver, Browse my computer, pick the "drivers" folder in here and tick "Include subfolders".
"@
    Set-Content -LiteralPath (Join-Path $plan.Dest 'How to install.txt') -Value $howto -Encoding UTF8
    Write-AppLog "Saved $ok drivers to $($plan.Dest) ($($failed.Count) failed)"
    foreach ($f in $failed) { Write-AppLog "  not saved: $f" }
    $msg = "Saved $ok driver$(if ($ok -ne 1) { 's' }) to:`n$($plan.Dest)`n`nTo put them on a PC, double-click Install these drivers.cmd in there."
    $pc = @($Sync.PrinterCopied | Where-Object { $_ })
    if ($pc.Count) { $msg += "`n`nPrinter installer$(if ($pc.Count -ne 1) { 's' }) copied to $(Join-Path (Split-Path -Parent $plan.Dest) 'Printer'):`n  " + ($pc -join "`n  "); Write-AppLog "Copied printer installers: $($pc -join ', ')" }
    if ($Sync.PrinterWhy) { $msg += "`n`nA printer installer couldn't be copied: $($Sync.PrinterWhy)"; Write-AppLog "Printer installer not copied: $($Sync.PrinterWhy)" }
    if ($failed.Count) { $msg +="`n`n$($failed.Count) couldn't be saved:`n" + (($failed | Select-Object -First 6) -join "`n") }
    if (Show-AppMessage $msg 'Saved' 'Open the folder' 'Close') { Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$($plan.Dest)`"" }
    Set-Status "Saved $ok driver$(if ($ok -ne 1) { 's' }) to $($plan.Dest)$(if ($failed.Count) { ", $($failed.Count) not saved (see the log)" })." $(if ($failed.Count) { 'Warn' } else { 'Good' })
}

function Set-SaveRoot {
    $dlg = New-Object HomeTools.FolderDialog
    $dlg.Description = 'Where should driver sets be saved? (A USB stick or NAS survives a fresh Windows.)'
    $dlg.SelectedPath = Get-SaveRoot
    if ($dlg.ShowDialog($script:Window) -ne 'OK') { return }
    $script:Settings.SaveRoot = $dlg.SelectedPath
    Save-AppSetting
    $script:UI.TxtRoot.Text = Get-SaveRoot
    Set-Status "Driver sets are now saved in $($dlg.SelectedPath)."
}

function Clear-WorkFolder {
    Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    # Leftovers of earlier runs that didn't close tidily (older than a day).
    Get-ChildItem -LiteralPath $script:WorkRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}
#endregion WORK

# ---------------------------------------------------------------------------
#  Main window
# ---------------------------------------------------------------------------
$mainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1280" Height="800" MinWidth="980" MinHeight="600" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" FontSize="14" Background="{Page}" Foreground="{Ink}" AllowDrop="True">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel x:Name="Root">
    <Border DockPanel.Dock="Top" Background="{Card}" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="18,12">
      <StackPanel Orientation="Horizontal">
        <Image x:Name="ImgLogo" Width="34" Height="34" Margin="0,0,12,0" RenderOptions.BitmapScalingMode="HighQuality"/>
        <StackPanel VerticalAlignment="Center">
          <TextBlock Text="Driver Extractor" FontSize="20" FontWeight="SemiBold"/>
          <TextBlock Text="Takes the drivers out of driver installers and this PC, each labelled with what it is for" Foreground="{Soft}" FontSize="12"/>
        </StackPanel>
      </StackPanel>
    </Border>
    <Border DockPanel.Dock="Bottom" Background="{Card}" BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="18,10">
      <DockPanel VerticalAlignment="Center">
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="BtnStop" Content="Stop" Style="{StaticResource Small}" Visibility="Collapsed" Margin="0,0,14,0"/>
          <Button x:Name="BtnLook" Style="{StaticResource Small}"/>
          <Button x:Name="BtnHelp" Content="Help" ToolTip="Help (F1)" Style="{StaticResource Small}"/>
          <Button x:Name="BtnAbout" Content="About" Style="{StaticResource Small}" Margin="0"/>
        </StackPanel>
        <TextBlock x:Name="TxtStatus" VerticalAlignment="Center" TextWrapping="Wrap" Foreground="{Soft}" Margin="0,0,16,0"/>
      </DockPanel>
    </Border>
    <ProgressBar x:Name="Progress" DockPanel.Dock="Bottom" Height="3" Foreground="{Accent}" Background="{Line}" BorderThickness="0" Visibility="Hidden"/>
    <Grid Margin="16,14,16,14">
      <Grid.ColumnDefinitions><ColumnDefinition Width="400"/><ColumnDefinition Width="14"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>

      <!-- Where to look -->
      <Border Style="{StaticResource Card}">
        <DockPanel Margin="12">
          <TextBlock DockPanel.Dock="Top" Text="1.  Where to look" Style="{StaticResource Head}" Margin="4,2,0,8"/>
          <WrapPanel DockPanel.Dock="Top" Margin="2,0,0,8">
            <Button x:Name="BtnAddFiles" Content="Add installers..." Style="{StaticResource Small}" Margin="0,0,6,6" ToolTip="Pick driver installer files (.exe, .zip, .cab, .msi, .7z). You can also drop files or folders on the window."/>
            <Button x:Name="BtnAddFolder" Content="Add folder..." Style="{StaticResource Small}" Margin="0,0,6,6" ToolTip="A folder of drivers or driver installers (its subfolders too). Nothing is written to it."/>
            <Button x:Name="BtnAddPc" Content="Add this PC's drivers" Style="{StaticResource Small}" Margin="0,0,6,6" ToolTip="Every driver on this PC from other companies, copied out with Windows' DISM tool (Windows asks for permission)"/>
          </WrapPanel>
          <StackPanel DockPanel.Dock="Bottom" Margin="2,10,0,0">
            <DockPanel>
              <Button x:Name="BtnRemoveAll" DockPanel.Dock="Right" Content="Remove all" Style="{StaticResource Small}" Margin="6,0,0,0"/>
              <Button x:Name="BtnRemove" DockPanel.Dock="Right" Content="Remove" Style="{StaticResource Small}" Margin="0" ToolTip="Take the picked place off the list"/>
              <TextBlock/>
            </DockPanel>
            <Border Background="{Band}" CornerRadius="6" Padding="10,8" Margin="0,10,0,0">
              <DockPanel>
                <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
                  <Button x:Name="BtnGet7z" Content="Get 7-Zip" Style="{StaticResource Small}" Margin="8,0,0,0" ToolTip="Install 7-Zip (free) with winget"/>
                  <Button x:Name="BtnChoose7z" Content="Choose 7z.exe..." Style="{StaticResource Small}" Margin="6,0,0,0" ToolTip="Use a 7z.exe that is somewhere else"/>
                </StackPanel>
                <TextBlock x:Name="TxtSevenZip" FontSize="12" TextWrapping="Wrap" VerticalAlignment="Center"/>
              </DockPanel>
            </Border>
            <Button x:Name="BtnFind" Content="2.  Find drivers" Style="{StaticResource Accent}" Margin="0,10,0,0" Padding="14,9" HorizontalAlignment="Stretch"/>
          </StackPanel>
          <Grid>
            <TextBlock x:Name="TxtNoSources" Foreground="{Soft}" TextWrapping="Wrap" Margin="6,8" LineHeight="20"
                       Text="Nothing on the list yet. Add driver installers (the .exe or .zip files from the makers' websites), a folder of them, or this PC's own drivers. You can also drop files and folders here."/>
            <ListBox x:Name="LstSources" BorderThickness="0" Background="Transparent" ScrollViewer.HorizontalScrollBarVisibility="Disabled">
              <ListBox.ItemTemplate><DataTemplate>
                <StackPanel>
                  <TextBlock Text="{Binding Name}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis" ToolTip="{Binding Path}"/>
                  <TextBlock Text="{Binding Info}" Foreground="{Soft}" FontSize="12" TextTrimming="CharacterEllipsis" Margin="0,2,0,0"/>
                  <TextBlock Text="{Binding Status}" Foreground="{Binding StatusBrush}" FontSize="12" FontWeight="SemiBold" TextWrapping="Wrap" Margin="0,2,0,0"/>
                </StackPanel>
              </DataTemplate></ListBox.ItemTemplate>
            </ListBox>
          </Grid>
        </DockPanel>
      </Border>

      <!-- The drivers -->
      <DockPanel Grid.Column="2">
        <Border DockPanel.Dock="Bottom" Style="{StaticResource Card}" Padding="12,10" Margin="0,10,0,0">
          <DockPanel>
            <Button x:Name="BtnSave" DockPanel.Dock="Right" Content="3.  Save ticked drivers" Style="{StaticResource Accent}" Margin="10,0,0,0" Padding="14,9"/>
            <Button x:Name="BtnChangeRoot" DockPanel.Dock="Right" Content="Change..." Style="{StaticResource Small}" Margin="8,0,0,0" ToolTip="Choose where driver sets are saved"/>
            <Button x:Name="BtnOpenRoot" DockPanel.Dock="Right" Content="Open" Style="{StaticResource Small}" Margin="8,0,0,0" ToolTip="Show the folder in Explorer"/>
            <StackPanel VerticalAlignment="Center">
              <TextBlock Text="Saved as a set in" Foreground="{Soft}" FontSize="12"/>
              <TextBlock x:Name="TxtRoot" TextTrimming="CharacterEllipsis"/>
            </StackPanel>
          </DockPanel>
        </Border>
        <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
            <Button x:Name="BtnAll" Content="Tick all" Style="{StaticResource Small}"/>
            <Button x:Name="BtnNone" Content="Tick none" Style="{StaticResource Small}" Margin="0"/>
          </StackPanel>
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Left" VerticalAlignment="Center">
            <Grid Width="250">
              <TextBox x:Name="TxtFind" Height="32" ToolTip="Find a driver by its device, kind, maker, file or installer"/>
              <StackPanel x:Name="TxtFindHint" Orientation="Horizontal" Margin="11,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False">
                <TextBlock Text="&#xE721;" FontFamily="Segoe MDL2 Assets" FontSize="12" Foreground="{Soft}" VerticalAlignment="Center" Margin="0,1,8,0"/>
                <TextBlock Text="Find a driver" Foreground="{Soft}" VerticalAlignment="Center"/>
              </StackPanel>
            </Grid>
            <Button x:Name="BtnClearFind" Content="Clear" Style="{StaticResource Small}" Height="32" Margin="8,0,0,0" IsEnabled="False" ToolTip="Empty the find box"/>
            <ComboBox x:Name="CmbKind" Width="200" Margin="8,0,0,0" ToolTip="Show one kind of driver"/>
          </StackPanel>
        </DockPanel>
        <TextBlock x:Name="TxtSummary" DockPanel.Dock="Top" Foreground="{Soft}" TextWrapping="Wrap" Margin="2,0,0,8"/>
        <Border Style="{StaticResource Card}" Padding="6">
          <Grid>
            <TextBlock x:Name="TxtNoDrivers" Foreground="{Soft}" TextWrapping="Wrap" Margin="12,10" LineHeight="20"
                       Text="The drivers found are listed here, each named after what it is for. Add places on the left and press Find drivers."/>
            <ListBox x:Name="LstDrivers" BorderThickness="0" Background="Transparent" ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                     VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.VirtualizationMode="Recycling">
              <ListBox.ItemTemplate><DataTemplate>
                <DockPanel>
                  <CheckBox DockPanel.Dock="Left" IsChecked="{Binding Use}" VerticalAlignment="Top" Margin="0,2,12,0"/>
                  <TextBlock DockPanel.Dock="Right" Text="{Binding Status}" Foreground="{Binding StatusBrush}" FontSize="12" FontWeight="SemiBold" VerticalAlignment="Top" Margin="12,3,4,0"/>
                  <StackPanel>
                    <TextBlock Text="{Binding Name}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis" ToolTip="{Binding Tip}"/>
                    <TextBlock Text="{Binding Info}" Foreground="{Soft}" FontSize="12" TextTrimming="CharacterEllipsis" Margin="0,2,0,0" ToolTip="{Binding InfPath}"/>
                  </StackPanel>
                </DockPanel>
              </DataTemplate></ListBox.ItemTemplate>
            </ListBox>
          </Grid>
        </Border>
      </DockPanel>
    </Grid>
  </DockPanel>
</Window>
'@.Replace('STYLES', $script:Styles)

function Set-Status([string]$Text, [string]$Tone = 'Soft') {
    $ui = $script:UI
    if (-not $ui) { return }
    $ui.TxtStatus.Text = $Text
    $ui.TxtStatus.Foreground = Get-Brush $Tone
}

function Invoke-Safely([scriptblock]$Action) {
    try { & $Action }
    catch {
        Write-AppLog "Error: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
        [void](Show-AppMessage "Something went wrong:`n`n$($_.Exception.Message)")
    }
}

function Update-KindList {
    $ui = $script:UI
    $was = [string]$ui.CmbKind.SelectedItem
    $kinds = @('All kinds') + @($script:Drivers | ForEach-Object { $_.Kind } | Sort-Object -Unique)
    $script:SettingKinds = $true
    $ui.CmbKind.ItemsSource = $kinds
    $ui.CmbKind.SelectedItem = $(if ($kinds -contains $was) { $was } else { 'All kinds' })
    $script:SettingKinds = $false
}

function Get-ShownDrivers {
    $ui = $script:UI
    $words = @($ui.TxtFind.Text.ToLowerInvariant() -split '\s+' | Where-Object { $_ })
    $kind = [string]$ui.CmbKind.SelectedItem
    return @($script:Drivers | Where-Object {
        if ($kind -and $kind -ne 'All kinds' -and $_.Kind -ne $kind) { return $false }
        $all = "$($_.Name) $($_.Models) $($_.Provider) $($_.Class) $($_.Inf) $($_.From)".ToLowerInvariant()
        foreach ($w in $words) { if (-not $all.Contains($w)) { return $false } }
        $true
    })
}

function Show-Drivers {
    $ui = $script:UI
    $shown = @(Get-ShownDrivers)
    $ui.LstDrivers.ItemsSource = $shown
    $ui.TxtNoDrivers.Visibility = if ($script:Drivers.Count) { 'Collapsed' } else { 'Visible' }
    if ($script:Drivers.Count) {
        $kinds = @($script:Drivers | Group-Object Kind | Sort-Object Count -Descending | Select-Object -First 4 | ForEach-Object { "$($_.Count) $($_.Name.ToLowerInvariant())" })
        $ui.TxtSummary.Text = "$($script:Drivers.Count) driver$(if ($script:Drivers.Count -ne 1) { 's' }) found ($($kinds -join ', ')$(if (@($script:Drivers | Group-Object Kind).Count -gt 4) { ' ...' }))." +
            $(if ($shown.Count -ne $script:Drivers.Count) { " $($shown.Count) shown." } else { '' })
    } else { $ui.TxtSummary.Text = '' }
    Update-Buttons
}

function Update-Buttons {
    $ui = $script:UI
    if ($script:Work) { return }
    $n = @($script:Drivers | Where-Object { $_.Use }).Count
    $ui.BtnSave.Content = if ($n) { "3.  Save $n ticked driver$(if ($n -ne 1) { 's' })" } else { '3.  Save ticked drivers' }
    $ui.BtnSave.IsEnabled = $n -gt 0
    $ui.BtnFind.IsEnabled = $script:Sources.Count -gt 0
    $ui.BtnRemove.IsEnabled = $null -ne $ui.LstSources.SelectedItem
    $ui.BtnRemoveAll.IsEnabled = $script:Sources.Count -gt 0
    $ui.BtnAddPc.IsEnabled = -not @($script:Sources | Where-Object { $_.Kind -eq 'pc' }).Count
    $ui.TxtNoSources.Visibility = if ($script:Sources.Count) { 'Collapsed' } else { 'Visible' }
    $ui.BtnAll.IsEnabled = $ui.BtnNone.IsEnabled = [bool]$script:Drivers.Count
}

# ---------------------------------------------------------------------------
#  Start
# ---------------------------------------------------------------------------
try {
    $window = New-XamlWindow $mainXaml
    $script:Window = $window
    $window.Title = "$script:AppName v$script:AppVersion"
    $area = [Windows.SystemParameters]::WorkArea
    $window.Width  = [Math]::Min($area.Width, [Math]::Max(1280, $area.Width * 0.72))
    $window.Height = [Math]::Min($area.Height, [Math]::Max(800, $area.Height * 0.82))
    $zoom = [Math]::Max(1.0, [Math]::Min(1.3, $area.Width / 1900.0))
    if ($zoom -gt 1.01) { $window.FindName('Root').LayoutTransform = New-Object Windows.Media.ScaleTransform $zoom, $zoom }
    $icon = Get-AssetImage 'Driver-Extractor.ico'
    if ($icon) { $window.Icon = $icon }
    $ui = @{}
    foreach ($n in 'ImgLogo', 'BtnStop', 'BtnLook', 'BtnHelp', 'BtnAbout', 'TxtStatus', 'Progress', 'BtnAddFiles', 'BtnAddFolder', 'BtnAddPc', 'BtnRemoveAll', 'BtnRemove',
                   'BtnGet7z', 'BtnChoose7z', 'TxtSevenZip', 'BtnFind', 'TxtNoSources', 'LstSources', 'BtnSave', 'BtnChangeRoot', 'BtnOpenRoot', 'TxtRoot', 'BtnAll', 'BtnNone',
                   'TxtFind', 'TxtFindHint', 'BtnClearFind', 'CmbKind', 'TxtSummary', 'TxtNoDrivers', 'LstDrivers') { $ui[$n] = $window.FindName($n) }
    $script:UI = $ui
    $ui.ImgLogo.Source = Get-AssetImage 'Driver-Extractor.png'
    $ui.LstSources.ItemsSource = $script:Sources
    $ui.TxtRoot.Text = Get-SaveRoot
    $ui.CmbKind.ItemsSource = @('All kinds'); $ui.CmbKind.SelectedIndex = 0

    $script:WorkTimer = New-Object Windows.Threading.DispatcherTimer
    $script:WorkTimer.Interval = [TimeSpan]::FromMilliseconds(300)
    $script:WorkTimer.Add_Tick({ Update-Work })

    $setLook = { $ui.BtnLook.Content = switch ($script:Settings.Look) { 'Dark' { 'Look: Dark' } 'System' { 'Look: Auto' } default { 'Look: Light' } } }
    & $setLook
    $ui.BtnLook.ToolTip = 'Light, dark, or the same as Windows. Used the next time the app starts.'
    $ui.BtnLook.Add_Click({
        $script:Settings.Look = switch ($script:Settings.Look) { 'Light' { 'Dark' } 'Dark' { 'System' } default { 'Light' } }
        Save-AppSetting; & $setLook
        Set-Status 'Look saved. It is used the next time the app starts.'
    })
    $ui.BtnHelp.Add_Click({ Show-Help })
    $window.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'F1') { $e.Handled = $true; Show-Help } })
    $ui.BtnAbout.Add_Click({ Show-About -Owner $window })
    $ui.BtnStop.Add_Click({ if ($script:Work -and $script:Work.Sync) { $script:Work.Sync.Cancel = $true; Set-Status 'Stopping after this step ...' 'Warn' } })

    $ui.BtnAddFiles.Add_Click({ Invoke-Safely { Add-Installers } })
    $ui.BtnAddFolder.Add_Click({ Invoke-Safely { Add-SourceFolder } })
    $ui.BtnAddPc.Add_Click({ Invoke-Safely { Add-Source 'pc' 'this-pc' } })
    $ui.BtnRemove.Add_Click({ $s = $ui.LstSources.SelectedItem; if ($s) { [void]$script:Sources.Remove($s); Update-Buttons } })
    $ui.BtnRemoveAll.Add_Click({ $script:Sources.Clear(); Update-Buttons })
    $ui.LstSources.Add_SelectionChanged({ Update-Buttons })
    $ui.LstSources.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Delete' -and $ui.LstSources.SelectedItem -and -not $script:Work) { [void]$script:Sources.Remove($ui.LstSources.SelectedItem); Update-Buttons } })
    $ui.BtnGet7z.Add_Click({ Invoke-Safely { Install-SevenZip } })
    $ui.BtnChoose7z.Add_Click({ Invoke-Safely { Select-SevenZip } })
    $ui.BtnFind.Add_Click({ Invoke-Safely { Start-Find } })
    $ui.BtnSave.Add_Click({ Invoke-Safely { Start-Save } })
    $ui.BtnChangeRoot.Add_Click({ Invoke-Safely { Set-SaveRoot } })
    $ui.BtnOpenRoot.Add_Click({ $r = Get-SaveRoot; if (-not (Test-Path -LiteralPath $r)) { New-Item -ItemType Directory -Path $r -Force | Out-Null }; Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$r`"" })

    $ui.TxtFind.Add_TextChanged({ $ui.TxtFindHint.Visibility = if ($ui.TxtFind.Text) { 'Collapsed' } else { 'Visible' }; $ui.BtnClearFind.IsEnabled = [bool]$ui.TxtFind.Text; Show-Drivers })
    $ui.BtnClearFind.Add_Click({ $ui.TxtFind.Clear(); [void]$ui.TxtFind.Focus() })
    $ui.TxtFind.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and $ui.TxtFind.Text) { $e.Handled = $true; $ui.TxtFind.Clear() } })
    $ui.CmbKind.Add_SelectionChanged({ if (-not $script:SettingKinds) { Show-Drivers } })
    $ui.BtnAll.Add_Click({ foreach ($d in @($ui.LstDrivers.ItemsSource)) { $d.Use = $true }; $ui.LstDrivers.Items.Refresh(); Update-Buttons })
    $ui.BtnNone.Add_Click({ foreach ($d in @($ui.LstDrivers.ItemsSource)) { $d.Use = $false }; $ui.LstDrivers.Items.Refresh(); Update-Buttons })
    # Ticking a box updates the count on the Save button.
    $window.AddHandler([Windows.Controls.Primitives.ToggleButton]::ClickEvent, [Windows.RoutedEventHandler]{ param($s, $e) if ($e.OriginalSource -is [Windows.Controls.CheckBox]) { Update-Buttons } })

    # Files and folders dropped on the window go on the list.
    $window.Add_DragOver({ param($s, $e) $e.Effects = if ($e.Data.GetDataPresent([Windows.DataFormats]::FileDrop) -and -not $script:Work) { 'Copy' } else { 'None' }; $e.Handled = $true })
    $window.Add_Drop({
        param($s, $e)
        if ($script:Work -or -not $e.Data.GetDataPresent([Windows.DataFormats]::FileDrop)) { return }
        foreach ($p in @($e.Data.GetData([Windows.DataFormats]::FileDrop))) {
            if (Test-Path -LiteralPath $p -PathType Container) { Add-Source 'folder' $p } elseif (Test-Path -LiteralPath $p -PathType Leaf) { Add-Source 'file' $p }
        }
    })

    $window.Add_ContentRendered({
        Update-SevenZip
        Update-Buttons
        Set-Status 'Add driver installers, a folder or this PC''s drivers on the left, then press Find drivers.'
    })
    $window.Add_Closing({
        param($s, $e)
        if ($script:Work) {
            if (-not (Show-AppMessage 'Driver Extractor is still working. Close anyway? (What it was doing is stopped.)' 'Close' 'Close' 'Keep open')) { $e.Cancel = $true; return }
            if ($script:Work.Sync) { $script:Work.Sync.Cancel = $true }
        }
    })
    $window.Add_Closed({ try { if ($script:Work -and $script:Work.PS) { $script:Work.PS.Stop() } } catch { Write-Verbose 'stop' }; Clear-WorkFolder })
    Write-AppLog "Started v$script:AppVersion from $script:ProgramDir"
    if ($env:DRIVER_EXTRACTOR_TEST_HOOK) { . $env:DRIVER_EXTRACTOR_TEST_HOOK }
    [void]$window.ShowDialog()
} catch {
    $inner = $_.Exception.InnerException
    $where = if ($inner -and $inner.ErrorRecord) { $inner.ErrorRecord.InvocationInfo.PositionMessage + ' ' + $inner.ErrorRecord.ScriptStackTrace } else { $_.InvocationInfo.PositionMessage }
    Write-AppLog "Error: $($_.Exception.Message) $where"
    [void][Windows.MessageBox]::Show("$script:AppName couldn't start:`n`n$($_.Exception.Message)`n`nDetails are in $script:LogPath", $script:AppName, 'OK', 'Error')
    exit 1
}
