param()

# dsh-print-screen 常驻截图助手（唯一的截图实现）。
#
# 启动一次，之后常驻读 stdin；每次截图只做「隐藏 DSH → 抓屏 → 显示冻结窗口」。
# 窗体、GDI 缓冲、画笔字体都只创建一次，跨请求复用。
#
# 行协议（ASCII，避免控制台编码问题）：
#   请求：<id>|<hide 0/1>|<delayMs>|<base64(outPath)>[|<base64(processName)>][|<selftest 0/1>]
#   应答：<id>|ok / <id>|cancel / <id>|error|<base64(message)>
#   启动完成：ready
#   stdin 关闭或收到 exit：退出
$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class SnapDpi {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr ctx);
  [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, System.Text.StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
  public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc callback, IntPtr lParam);
  [DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
  [DllImport("dwmapi.dll")] public static extern int DwmFlush();
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hwnd, int attr, out RECT rect, int size);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool attach);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern void SwitchToThisWindow(IntPtr hWnd, bool altTab);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr insertAfter, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern bool RedrawWindow(IntPtr hWnd, IntPtr rect, IntPtr region, uint flags);
  [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int index);
  [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int index, int value);
  [DllImport("user32.dll")] public static extern bool SetLayeredWindowAttributes(IntPtr hWnd, uint colorKey, byte alpha, uint flags);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("user32.dll", SetLastError = true)] public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
  [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr hWnd, int id);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool PeekMessage(IntPtr lpMsg, IntPtr hWnd, uint filterMin, uint filterMax, uint remove);
  [DllImport("user32.dll")] public static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);
  public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
  public struct POINT { public int X; public int Y; }
}
public static class SnapBlit {
  [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
  [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr hdc);
  [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr hdc);
  [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr hdc, IntPtr obj);
  [DllImport("gdi32.dll")] public static extern bool BitBlt(IntPtr hdcDest, int x, int y, int w, int h, IntPtr hdcSrc, int sx, int sy, int rop);
  [DllImport("gdi32.dll")] public static extern IntPtr CreateDIBSection(IntPtr hdc, ref BITMAPINFO bmi, uint usage, out IntPtr bits, IntPtr hSection, uint offset);
  [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr obj);
  public struct BITMAPINFOHEADER {
    public uint biSize; public int biWidth; public int biHeight;
    public ushort biPlanes; public ushort biBitCount; public uint biCompression;
    public uint biSizeImage; public int biXPelsPerMeter; public int biYPelsPerMeter;
    public uint biClrUsed; public uint biClrImportant;
  }
  public struct BITMAPINFO { public BITMAPINFOHEADER bmiHeader; public uint bmiColors; }
  public const int SRCCOPY = 0x00CC0020;
  public static IntPtr CreateDib(int w, int h, out IntPtr bits) {
    var bmi = new BITMAPINFO();
    bmi.bmiHeader.biSize = (uint)Marshal.SizeOf(typeof(BITMAPINFOHEADER));
    bmi.bmiHeader.biWidth = w;
    bmi.bmiHeader.biHeight = -h;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = 0;
    IntPtr dc = GetDC(IntPtr.Zero);
    IntPtr dib = CreateDIBSection(dc, ref bmi, 0, out bits, IntPtr.Zero, 0);
    ReleaseDC(IntPtr.Zero, dc);
    return dib;
  }
}
"@

$dpiReady = $false
try { $dpiReady = [SnapDpi]::SetProcessDpiAwarenessContext([IntPtr](-4)) } catch { $dpiReady = $false }
if (-not $dpiReady) {
  try { [SnapDpi]::SetProcessDpiAwareness(2) | Out-Null; $dpiReady = $true } catch { $dpiReady = $false }
}
if (-not $dpiReady) {
  try { [SnapDpi]::SetProcessDPIAware() | Out-Null } catch { }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

function Write-SnapLog {
  param([string]$Text)
  try {
    $path = Join-Path $env:TEMP 'dsh-print-screen-helper.log'
    $info = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
    if ($info -ne $null -and $info.Length -gt 262144) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    Add-Content -LiteralPath $path -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $Text) -Encoding UTF8
  } catch { }
}

# 跨请求复用的状态
$script:snap = @{
  bitmap = $null
  dib = [IntPtr]::Zero
  screenDc = [IntPtr]::Zero
  memDc = [IntPtr]::Zero
  oldObj = [IntPtr]::Zero
  form = $null
  outPath = ''
  saved = $false
  dragging = $false
  firstMove = $false
  ready = $false
  origin = [System.Drawing.Point]::Empty
  rect = [System.Drawing.Rectangle]::Empty
  hidden = @()
  focus = [IntPtr]::Zero
}
$script:ui = $null

function Ensure-Surface {
  $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
  if ($null -ne $script:snap.bitmap -and $script:snap.bitmap.Width -eq $bounds.Width -and $script:snap.bitmap.Height -eq $bounds.Height) {
    return $bounds
  }
  if ($null -ne $script:snap.bitmap) { $script:snap.bitmap.Dispose() }
  if ($script:snap.dib -ne [IntPtr]::Zero) {
    [SnapBlit]::SelectObject($script:snap.memDc, $script:snap.oldObj) | Out-Null
    [SnapBlit]::DeleteDC($script:snap.memDc) | Out-Null
    [SnapBlit]::ReleaseDC([IntPtr]::Zero, $script:snap.screenDc) | Out-Null
    [SnapBlit]::DeleteObject($script:snap.dib) | Out-Null
  }
  $bits = [IntPtr]::Zero
  $script:snap.dib = [SnapBlit]::CreateDib($bounds.Width, $bounds.Height, [ref]$bits)
  $script:snap.screenDc = [SnapBlit]::GetDC([IntPtr]::Zero)
  $script:snap.memDc = [SnapBlit]::CreateCompatibleDC($script:snap.screenDc)
  $script:snap.oldObj = [SnapBlit]::SelectObject($script:snap.memDc, $script:snap.dib)
  $script:snap.bitmap = New-Object System.Drawing.Bitmap(
    $bounds.Width,
    $bounds.Height,
    ($bounds.Width * 4),
    [System.Drawing.Imaging.PixelFormat]::Format32bppRgb,
    $bits
  )
  if ($null -ne $script:snap.form) {
    $script:snap.form.Bounds = New-Object System.Drawing.Rectangle($bounds.Left, $bounds.Top, $bounds.Width, $bounds.Height)
  }
  return $bounds
}

# 关闭冻结窗口：直接隐藏。DSH 全程没有被 SW_HIDE，
# 画面一直由它自己保持着，所以隐藏后不会再闪出白色首帧。
function Close-SnapForm {
  if ($null -eq $script:snap.form) { return }
  try { $script:snap.form.Hide() } catch { }
}

function Ensure-Form {
  if ($null -ne $script:snap.form) { return $script:snap.form }

  $edgePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(200, 0, 0, 0), 1)
  $linePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 76, 154, 255), 1)
  $hintFont = New-Object System.Drawing.Font('Microsoft YaHei UI', 11)
  $hintBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
  $hintShadow = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(160, 0, 0, 0))
  $script:ui = @{
    edgePen = $edgePen
    linePen = $linePen
    hintFont = $hintFont
    hintBrush = $hintBrush
    hintShadow = $hintShadow
  }

  $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
  $form = New-Object System.Windows.Forms.Form
  $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
  $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
  $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
  $form.Bounds = New-Object System.Drawing.Rectangle($bounds.Left, $bounds.Top, $bounds.Width, $bounds.Height)
  $form.TopMost = $true
  $form.ShowInTaskbar = $false
  $form.Cursor = [System.Windows.Forms.Cursors]::Cross
  $form.BackColor = [System.Drawing.Color]::Black
  $form.BackgroundImageLayout = [System.Windows.Forms.ImageLayout]::None
  $form.KeyPreview = $true
  $doubleBuffered = [System.Windows.Forms.Control].GetProperty(
    'DoubleBuffered',
    [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
  )
  if ($doubleBuffered -ne $null) { $doubleBuffered.SetValue($form, $true) }

  $form.Add_MouseDown({
    param($sender, $eventArgs)
    # 冻结层刚盖上来、画面还在换（先 A 帧后 B 帧）时不接受拖框，
    # 否则可能框到一帧正在被重写的位图。
    if (-not $script:snap.ready) { return }
    if ($eventArgs.Button -ne [System.Windows.Forms.MouseButtons]::Left) {
      Close-SnapForm
      return
    }
    $script:snap.dragging = $true
    $script:snap.firstMove = $true
    $script:snap.origin = $eventArgs.Location
    $script:snap.rect = New-Object System.Drawing.Rectangle($eventArgs.X, $eventArgs.Y, 0, 0)
    $script:snap.form.Invalidate()
  })

  $form.Add_MouseMove({
    param($sender, $eventArgs)
    if (-not $script:snap.dragging) { return }
    $oldRect = $script:snap.rect
    $left = [Math]::Min($script:snap.origin.X, $eventArgs.X)
    $top = [Math]::Min($script:snap.origin.Y, $eventArgs.Y)
    $right = [Math]::Max($script:snap.origin.X, $eventArgs.X)
    $bottom = [Math]::Max($script:snap.origin.Y, $eventArgs.Y)
    $script:snap.rect = [System.Drawing.Rectangle]::FromLTRB($left, $top, $right, $bottom)
    if ($script:snap.firstMove) {
      $script:snap.firstMove = $false
      $script:snap.form.Invalidate()
    } else {
      $dirty = [System.Drawing.Rectangle]::Union($oldRect, $script:snap.rect)
      $dirty.Inflate(12, 40)
      $script:snap.form.Invalidate($dirty)
    }
  })

  $form.Add_MouseUp({
    param($sender, $eventArgs)
    if (-not $script:snap.ready) { return }
    if (-not $script:snap.dragging) { return }
    $script:snap.dragging = $false
    $rect = $script:snap.rect
    if ($rect.Width -ge 4 -and $rect.Height -ge 4) {
      $bitmap = $script:snap.bitmap
      $safeLeft = [Math]::Max(0, [Math]::Min($rect.Left, $bitmap.Width - 1))
      $safeTop = [Math]::Max(0, [Math]::Min($rect.Top, $bitmap.Height - 1))
      $safeRight = [Math]::Max($safeLeft + 1, [Math]::Min($rect.Right, $bitmap.Width))
      $safeBottom = [Math]::Max($safeTop + 1, [Math]::Min($rect.Bottom, $bitmap.Height))
      $cropRect = New-Object System.Drawing.Rectangle($safeLeft, $safeTop, ($safeRight - $safeLeft), ($safeBottom - $safeTop))
      $crop = $bitmap.Clone($cropRect, $bitmap.PixelFormat)
      try {
        $crop.Save($script:snap.outPath, [System.Drawing.Imaging.ImageFormat]::Png)
        $script:snap.saved = $true
      } finally {
        $crop.Dispose()
      }
    }
    Close-SnapForm
  })

  $form.Add_KeyDown({
    param($sender, $eventArgs)
    if ($eventArgs.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
      Close-SnapForm
    }
  })

  $form.Add_Paint({
    param($sender, $eventArgs)
    if (-not $script:snap.painted) {
      $script:snap.painted = $true
      Write-SnapLog ("first paint {0}ms after show" -f [int]((Get-Date) - $script:snap.shownAt).TotalMilliseconds)
    }
    $g = $eventArgs.Graphics
    # 关闭时整屏刷黑（盖住 DSH 的首帧白色），其余时候贴冻结画面。
    # 用 GDI 的 BitBlt 把冻结画面直接贴到窗口 DC 上：比 WinForms 画 BackgroundImage
    # 快一个数量级（整屏 7680×2160 的 BackgroundImage 首次绘制要 ~500ms）
    $clip = $eventArgs.ClipRectangle
    if ($clip.Width -gt 0 -and $clip.Height -gt 0 -and $script:snap.memDc -ne [IntPtr]::Zero) {
      $hdc = $g.GetHdc()
      try {
        [SnapBlit]::BitBlt(
          $hdc, $clip.X, $clip.Y, $clip.Width, $clip.Height,
          $script:snap.memDc, $clip.X, $clip.Y, [SnapBlit]::SRCCOPY
        ) | Out-Null
      } finally {
        $g.ReleaseHdc($hdc)
      }
    }
    $r = $script:snap.rect
    if ($script:snap.dragging -and $r.Width -gt 1 -and $r.Height -gt 1) {
      $g.DrawRectangle($script:ui.edgePen, $r.Left, $r.Top, [Math]::Max(1, $r.Width - 1), [Math]::Max(1, $r.Height - 1))
      if ($r.Width -ge 4 -and $r.Height -ge 4) {
        $g.DrawRectangle($script:ui.linePen, ($r.Left + 1), ($r.Top + 1), [Math]::Max(1, $r.Width - 3), [Math]::Max(1, $r.Height - 3))
      }
      $text = "$($r.Width) × $($r.Height)"
      if ($r.Top -ge 32) { $textY = $r.Top - 28 } else { $textY = $r.Bottom + 6 }
      $g.DrawString($text, $script:ui.hintFont, $script:ui.hintShadow, ($r.Left + 1), ($textY + 1))
      $g.DrawString($text, $script:ui.hintFont, $script:ui.hintBrush, $r.Left, $textY)
    }
    $hint = '拖动框选区域 · Esc 取消'
    $g.DrawString($hint, $script:ui.hintFont, $script:ui.hintShadow, 41, 25)
    $g.DrawString($hint, $script:ui.hintFont, $script:ui.hintBrush, 40, 24)
  })

  $script:snap.form = $form
  return $form
}

function Get-TargetWindows {
  param([string]$OnlyProcess, $Into)
  $pids = New-Object System.Collections.ArrayList
  foreach ($proc in @(Get-Process -Name $OnlyProcess -ErrorAction SilentlyContinue)) {
    if ($null -ne $proc) { [void]$pids.Add([uint32]$proc.Id) }
  }
  $callback = [SnapDpi+EnumProc]{
    param($hWnd, $lParam)
    if (-not [SnapDpi]::IsWindowVisible($hWnd)) { return $true }
    $windowPid = 0
    [SnapDpi]::GetWindowThreadProcessId($hWnd, [ref]$windowPid) | Out-Null
    $buffer = New-Object System.Text.StringBuilder 512
    [void][SnapDpi]::GetWindowText($hWnd, $buffer, 512)
    $title = $buffer.ToString()
    $matched = $pids -contains $windowPid
    if (-not $matched) {
      # DSH 窗口标题以 “DeepSeek Harness” 结尾；宿主进程名未必叫这个，所以标题也算一条线索
      $matched = $title.TrimEnd().EndsWith($OnlyProcess, [System.StringComparison]::OrdinalIgnoreCase)
    }
    if ($matched) { [void]$Into.Add(@{ hwnd = $hWnd; title = $title }) }
    return $true
  }
  [SnapDpi]::EnumWindows($callback, [IntPtr]::Zero) | Out-Null
  Write-SnapLog ("target {0}: pids={1} matched={2}" -f $OnlyProcess, $pids.Count, $Into.Count)
}

function Hide-TargetWindows {
  param($Targets, $Into)
  foreach ($target in $Targets) {
    # 不隐藏窗口，而是把它变成“全透明”（WS_EX_LAYERED + alpha=0）：
    # 窗口状态、Z 序、焦点、GPU 画面都不变，所以恢复时不会重绘出白帧；
    # 画面上它消失了，抓屏就能拍到后面的内容。
    $style = 0
    try { $style = [SnapDpi]::GetWindowLong($target.hwnd, -20) } catch { $style = 0 }
    $applied = $false
    try {
      [SnapDpi]::SetWindowLong($target.hwnd, -20, ($style -bor 0x80000)) | Out-Null
      $applied = [SnapDpi]::SetLayeredWindowAttributes($target.hwnd, 0, 0, 0x2)
    } catch { $applied = $false }
    $fallback = $false
    if (-not $applied) {
      # 个别窗口不接受分层样式，退回 SW_HIDE（会有白帧，但总比把 DSH 截进去好）
      try {
        [SnapDpi]::ShowWindow($target.hwnd, 0) | Out-Null
        $fallback = $true
      } catch { }
    }
    [void]$Into.Add(@{
      hwnd = $target.hwnd
      title = $target.title
      style = $style
      ret = $applied
      fallback = $fallback
      zoomed = [SnapDpi]::IsZoomed($target.hwnd)
    })
  }
}

# 冻结层「对用户可见、对截图不可见」：WDA_EXCLUDEFROMCAPTURE（Win10 2004+）。
# 有了它才能先把冻结层盖到屏幕上、再隐藏 DSH —— 用户看不到 DSH 消失那一下。
function Enable-CaptureExclusion {
  param($Form)
  try {
    if ([Environment]::OSVersion.Version.Build -lt 19041) { return $false }
    $null = $Form.Handle    # 取一次句柄，确保窗口对象已经建出来
    return [SnapDpi]::SetWindowDisplayAffinity($Form.Handle, 0x11)
  } catch {
    return $false
  }
}

function Restore-TargetWindows {
  param($Hidden, $Focus, [switch]$RestoreFocus)
  $focusHwnd = [IntPtr]::Zero
  if ($null -ne $Focus) {
    try { $focusHwnd = [IntPtr]$Focus } catch { $focusHwnd = [IntPtr]::Zero }
  }
  $restored = 0
  foreach ($entry in $Hidden) {
    $handle = [IntPtr]::Zero
    try { $handle = [IntPtr]$entry.hwnd } catch { $handle = [IntPtr]::Zero }
    if ($handle -eq [IntPtr]::Zero) { continue }
    if ($entry.fallback) {
      if ($entry.zoomed) { [SnapDpi]::ShowWindow($handle, 3) | Out-Null }
      else { [SnapDpi]::ShowWindow($handle, 5) | Out-Null }
    } else {
      # 恢复不透明并去掉分层样式（窗口从未被隐藏，画面不用重绘）
      try { [SnapDpi]::SetLayeredWindowAttributes($handle, 0, 255, 0x2) | Out-Null } catch { }
      try { [SnapDpi]::SetWindowLong($handle, -20, [int]$entry.style) | Out-Null } catch { }
    }
    # 提到 Z 序最前：否则窗口虽然回到原位，仍可能被同屏幕的其它窗口压住
    [SnapDpi]::SetWindowPos($handle, [IntPtr]::Zero, 0, 0, 0, 0, 0x0003) | Out-Null   # HWND_TOP | SWP_NOMOVE | SWP_NOSIZE
    $restored++
  }
  if ($focusHwnd -eq [IntPtr]::Zero -and $Hidden.Count -gt 0) {
    try { $focusHwnd = [IntPtr]$Hidden[0].hwnd } catch { $focusHwnd = [IntPtr]::Zero }
  }
  if ($RestoreFocus -and $focusHwnd -ne [IntPtr]::Zero) {
    # 还原后把主窗口抢回前台：不这样做窗口会留在别的窗口后面，
    # 表现就是「任务栏有图标、点一下才出来」
    $foreground = [SnapDpi]::GetForegroundWindow()
    if ($foreground -ne $focusHwnd) {
      $foregroundPid = 0
      $foregroundThread = [SnapDpi]::GetWindowThreadProcessId($foreground, [ref]$foregroundPid)
      $myThread = [SnapDpi]::GetCurrentThreadId()
      $attached = $false
      try {
        if ($foregroundThread -ne 0 -and $foregroundThread -ne $myThread) {
          $attached = [SnapDpi]::AttachThreadInput($myThread, $foregroundThread, $true)
        }
        [SnapDpi]::BringWindowToTop($focusHwnd) | Out-Null
        [SnapDpi]::SwitchToThisWindow($focusHwnd, $false)
        [SnapDpi]::SetForegroundWindow($focusHwnd) | Out-Null
      } finally {
        if ($attached) { [SnapDpi]::AttachThreadInput($myThread, $foregroundThread, $false) | Out-Null }
      }
    }
    Write-SnapLog ("restore focus hwnd={0} fgBefore={1} fgAfter={2}" -f $focusHwnd, $foreground, [SnapDpi]::GetForegroundWindow())
  }
  return $restored
}

# 当前前台窗口标题，写日志用
function Get-ForegroundTitle {
  try {
    $handle = [SnapDpi]::GetForegroundWindow()
    if ($handle -eq [IntPtr]::Zero) { return '(none)' }
    $buffer = New-Object System.Text.StringBuilder 512
    [void][SnapDpi]::GetWindowText($handle, $buffer, 512)
    return $buffer.ToString()
  } catch {
    return '(unknown)'
  }
}

function Copy-ScreenToBuffer {
  $bounds = Ensure-Surface
  $ok = $false
  foreach ($screen in [System.Windows.Forms.Screen]::AllScreens) {
    $b = $screen.Bounds
    $ok = [SnapBlit]::BitBlt(
      $script:snap.memDc, ($b.X - $bounds.Left), ($b.Y - $bounds.Top), $b.Width, $b.Height,
      $script:snap.screenDc, $b.X, $b.Y, [SnapBlit]::SRCCOPY
    ) -or $ok
  }
  if (-not $ok) {
    # 兜底：GDI+ 逐屏拷贝
    $graphics = [System.Drawing.Graphics]::FromImage($script:snap.bitmap)
    try {
      foreach ($screen in [System.Windows.Forms.Screen]::AllScreens) {
        $b = $screen.Bounds
        $graphics.CopyFromScreen($b.X, $b.Y, ($b.X - $bounds.Left), ($b.Y - $bounds.Top), $b.Size)
      }
    } finally {
      $graphics.Dispose()
    }
  }
  return $bounds
}

# 冻结层已经盖住屏幕之后，只需要把「被隐藏窗口占的那几块」重抓一遍，
# 代替整屏重抓（整屏 7680×2150 要 70~145ms，一块窗口通常 3~10ms）。
# 返回重抓了几块，并把对应区域标记为需要重绘。
function Update-CaptureRects {
  param($Hidden, $Bounds)
  $patched = 0
  if ($null -eq $script:snap.form -or $script:snap.memDc -eq [IntPtr]::Zero) { return 0 }
  foreach ($entry in $Hidden) {
    try {
      $rect = [SnapDpi+RECT]::new()
      [SnapDpi]::GetWindowRect([IntPtr]$entry.hwnd, [ref]$rect) | Out-Null
      $w = [int]($rect.Right - $rect.Left)
      $h = [int]($rect.Bottom - $rect.Top)
      if ($w -le 0 -or $h -le 0) { continue }
      # 外扩 24px：DWM 窗口阴影画在窗口矩形外面，不一起重抓会留下一圈鬼影
      $pad = 24
      # 可见窗口矩形（DWM 扩展边框）：最大化窗口的可见范围到工作区为止，
      # 不含 GetWindowRect 多出来的那圈不可见边框，用它判断有没有真的盖住任务栏。
      $vis = [SnapDpi+RECT]::new()
      $dwmOk = $false
      try { $dwmOk = ([SnapDpi]::DwmGetWindowAttribute([IntPtr]$entry.hwnd, 9, [ref]$vis, 16) -eq 0) } catch { $dwmOk = $false }
      if (-not $dwmOk) {
        $vis = $rect
        # DWM 取不到时，最大化窗口的 GetWindowRect 含不可见边框，按工作区算
        try { if ([SnapDpi]::IsZoomed([IntPtr]$entry.hwnd)) { $vis.Bottom = $vis.Top; } } catch { }
      }
      $left = [int]$rect.Left - $pad
      $top = [int]$rect.Top - $pad
      $right = [int]$rect.Right + $pad
      $bottom = [int]$rect.Bottom + $pad
      # 任务栏（时钟/天气块）在窗口下方，隐藏窗口时它会重绘；把它排进补抓范围，
      # 读到的就是重绘中的半帧（日期行出现重影）。补抓按显示器逐一裁剪，每块屏
      # 取它的 WorkingArea（天然不含任务栏）；跨屏窗口在每块屏上各补一块，
      # 不会被裁到只剩一块屏。只有可见窗口真的盖住该屏任务栏（全屏窗口）时才放开。
      foreach ($screen in [System.Windows.Forms.Screen]::AllScreens) {
        try {
          $sb = $screen.Bounds
          $area = $screen.WorkingArea
          # 只看可见窗口在「这块屏上」的那部分有没有越出工作区；
          # 窗口在别的屏上时不参与这一块屏的判断，否则会误判成盖住任务栏。
          $vcl = [Math]::Max([int]$vis.Left, [int]$sb.Left)
          $vct = [Math]::Max([int]$vis.Top, [int]$sb.Top)
          $vcr = [Math]::Min([int]$vis.Right, [int]$sb.Right)
          $vcb = [Math]::Min([int]$vis.Bottom, [int]$sb.Bottom)
          $coversTaskbar = $false
          if ($vcr -gt $vcl -and $vcb -gt $vct) {
            $coversTaskbar = ($vcr -gt $area.Right) -or ($vcb -gt $area.Bottom) -or ($vcl -lt $area.Left) -or ($vct -lt $area.Top)
          }
          $limit = $area
          if ($coversTaskbar) { $limit = $sb }
          $cl = [Math]::Max($left, [Math]::Max($limit.Left, $Bounds.Left))
          $ct = [Math]::Max($top, [Math]::Max($limit.Top, $Bounds.Top))
          $cr = [Math]::Min($right, [Math]::Min($limit.Right, $Bounds.Right))
          $cb = [Math]::Min($bottom, [Math]::Min($limit.Bottom, $Bounds.Bottom))
          $cw = $cr - $cl
          $ch = $cb - $ct
          if ($cw -le 0 -or $ch -le 0) { continue }
          $ok = [SnapBlit]::BitBlt(
            $script:snap.memDc, ($cl - $Bounds.Left), ($ct - $Bounds.Top), $cw, $ch,
            $script:snap.screenDc, $cl, $ct, [SnapBlit]::SRCCOPY
          )
          if ($ok) {
            $patched++
            $script:snap.form.Invalidate((New-Object System.Drawing.Rectangle(($cl - $Bounds.Left), ($ct - $Bounds.Top), $cw, $ch)))
          }
        } catch { }
      }
    } catch { }
  }
  return $patched
}
function Invoke-Capture {
  param(
    [Parameter(Mandatory = $true)][string]$OutPath,
    [bool]$Hide = $true,
    [int]$DelayMs = 30,
    [string]$OnlyProcess = 'DeepSeek Harness',
    [bool]$SelfTest = $false
  )

  $script:snap.saved = $false
  $script:snap.outPath = $OutPath
  $script:snap.dragging = $false
  $script:snap.firstMove = $false
  $script:snap.ready = $false
  $script:snap.rect = [System.Drawing.Rectangle]::Empty

  $hidden = New-Object System.Collections.ArrayList
  $focus = [IntPtr]::Zero
  # 隐藏之前谁在前台。只有 DSH 本来就是前台窗口时，还原后才把它提回前台；
  # 从浏览器/行情软件按全局热键截图时抢焦点会把用户从正在看的窗口里拽出来。
  $foregroundBefore = [SnapDpi]::GetForegroundWindow()
  $restoreFocus = $false

  # 先抓一帧（这时 DSH 还看得见），把冻结层盖上去。冻结层对截图不可见
  # （WDA_EXCLUDEFROMCAPTURE），所以接下来可以放心隐藏 DSH、再重抓一帧干净的。
  # 原来是「先隐藏 → 等 60ms → 抓屏 70ms → 冻结层首帧 30ms」，这一百多毫秒里
  # DSH 的位置会露出后面的桌面，看起来就是 DSH 闪了一下。
  $form = Ensure-Form
  $preCovered = $false
  if ($Hide -and -not $SelfTest -and (Enable-CaptureExclusion -Form $form)) {
    try {
    $coverWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $coverBounds = Copy-ScreenToBuffer
    $coverCaptureMs = $coverWatch.ElapsedMilliseconds
    $form.Bounds = New-Object System.Drawing.Rectangle($coverBounds.Left, $coverBounds.Top, $coverBounds.Width, $coverBounds.Height)
    $script:snap.painted = $false
    $script:snap.shownAt = Get-Date
    $form.Show()
    $form.Activate()
    # 立刻同步画一帧：窗口先合成出黑底、再等 40ms 才画，就会闪一下黑。
    # Refresh() 把 Paint 拉到这次合成之前，窗口一出现就已经是冻结画面。
    $form.Refresh()
    [System.Windows.Forms.Application]::DoEvents()
    $coverDeadline = [DateTime]::Now.AddMilliseconds(400)
    while (-not $script:snap.painted -and [DateTime]::Now -lt $coverDeadline) {
      [System.Windows.Forms.Application]::DoEvents()
      Start-Sleep -Milliseconds 2
    }
    $coverWatch.Stop()
    Write-SnapLog ("cover {0}ms (frameA={1}ms) painted={2}" -f $coverWatch.ElapsedMilliseconds, $coverCaptureMs, $script:snap.painted)
    $preCovered = $true
    } catch {
      # 覆盖阶段出任何问题都不能把屏幕留在冻结层上
      Write-SnapLog ("cover failed: " + $_.Exception.Message)
      try { $form.Hide() } catch { }
      $preCovered = $false
    }
  }

  if ($Hide) {
    $targets = New-Object System.Collections.ArrayList
    Get-TargetWindows -OnlyProcess $OnlyProcess -Into $targets
    Hide-TargetWindows -Targets $targets -Into $hidden
    # 还原后要把主窗口抢回前台，否则它会留在其它窗口后面（任务栏看得见、点一下才回来）。
    # 匹配到的可能不止一个窗口（弹出层、提示框），挑面积最大的那个当主窗口。
    if ($hidden.Count -gt 0) {
      $bestArea = 0
      foreach ($entry in $hidden) {
        try {
          $rect = [SnapDpi+RECT]::new()
          [SnapDpi]::GetWindowRect([IntPtr]$entry.hwnd, [ref]$rect) | Out-Null
          $area = ([int64]($rect.Right - $rect.Left)) * ([int64]($rect.Bottom - $rect.Top))
          if ($area -gt $bestArea) { $bestArea = $area; $focus = [IntPtr]$entry.hwnd }
        } catch { }
      }
      if ($focus -eq [IntPtr]::Zero) {
        try { $focus = [IntPtr]$hidden[0].hwnd } catch { $focus = [IntPtr]::Zero }
      }
      # 前台窗口是这批被隐藏的窗口之一（通常是主窗口，也可能是弹出层）才还焦点
      foreach ($entry in $hidden) {
        try { if ([IntPtr]$entry.hwnd -eq $foregroundBefore) { $restoreFocus = $true } } catch { }
      }
    }
    if ($hidden.Count -gt 0) {
      # 只记标题长度，不记标题本身：标题常含会话名、文件名、网页标题，属于隐私
      $detail = ($hidden | ForEach-Object { "len={0}[alpha={1},fallback={2}]" -f $_.title.Length, $_.ret, $_.fallback }) -join ' || '
      Write-SnapLog ("hide {0}: {1}" -f $hidden.Count, $detail)
      # 过渡动画关不掉时退回长一点的等待，避免抓到渐隐残影
      $settle = 60
      if (@($hidden | Where-Object { $_.fallback }).Count -gt 0) { $settle = 200 }
      if ($preCovered -and $settle -lt 200) {
        # 屏幕已经被冻结层盖住，这里只为等 DWM 把「DSH 已隐藏」合成出来
        try { [SnapDpi]::DwmFlush() | Out-Null } catch { }
        $settle = 8
      }
      Start-Sleep -Milliseconds $settle
    } elseif ($DelayMs -gt 0) { Start-Sleep -Milliseconds $DelayMs }
  } elseif ($DelayMs -gt 0) {
    Start-Sleep -Milliseconds $DelayMs
  }

  $result = @{ status = 'cancel'; hidden = $hidden; focus = $focus }
  $windowsRestored = $false

  try {
    $captureWatch = [System.Diagnostics.Stopwatch]::StartNew()
    if ($preCovered) {
      # 冻结层已经盖住屏幕，只补抓 DSH 占的那几块，不再整屏重抓
      $patched = Update-CaptureRects -Hidden $hidden -Bounds $coverBounds
      $captureWatch.Stop()
      Write-SnapLog ("patch {0} rects {1}ms" -f $patched, $captureWatch.ElapsedMilliseconds)
    } else {
      $bounds = Copy-ScreenToBuffer
      $captureWatch.Stop()
      Write-SnapLog ("capture {0}ms" -f $captureWatch.ElapsedMilliseconds)
    }

    if ($SelfTest) {
      $cropRect = New-Object System.Drawing.Rectangle(10, 10, 320, 200)
      $crop = $script:snap.bitmap.Clone($cropRect, $script:snap.bitmap.PixelFormat)
      try {
        $crop.Save($OutPath, [System.Drawing.Imaging.ImageFormat]::Png)
        $script:snap.saved = $true
      } finally {
        $crop.Dispose()
      }
      if ($script:snap.saved) { $result.status = 'ok' }
      # 自测模式走的也是同一套隐藏逻辑，不能提前 return 把 DSH 留成透明层：
      # 窗口看不见却还能点到，用户会以为程序挂了。
      if ($hidden.Count -gt 0) {
        Restore-TargetWindows -Hidden $hidden -Focus $focus -RestoreFocus:$restoreFocus | Out-Null
        $hidden.Clear()
        $result.hidden = @()
      }
      return $result
    }

    $form = Ensure-Form
    if ($preCovered) {
      # 只重绘补抓过的那几块（Invalidate 已经在 Update-CaptureRects 里做过）
      $script:snap.painted = ($patched -le 0)
      $script:snap.shownAt = Get-Date
      [System.Windows.Forms.Application]::DoEvents()
    } else {
      $form.Bounds = New-Object System.Drawing.Rectangle($bounds.Left, $bounds.Top, $bounds.Width, $bounds.Height)
      $script:snap.painted = $false
      $script:snap.shownAt = Get-Date
      $form.Show()
      $form.Activate()
      [System.Windows.Forms.Application]::DoEvents()
    }

    # 等冻结画面真正画出来再还原 DSH，否则会看到 DSH 闪一下
    $paintDeadline = [DateTime]::Now.AddMilliseconds(500)
    # 用户按 Esc 提前关掉冻结层时别再等它重绘（否则白等 500ms）
    while (-not $script:snap.painted -and $form.Visible -and [DateTime]::Now -lt $paintDeadline) {
      [System.Windows.Forms.Application]::DoEvents()
      Start-Sleep -Milliseconds 2
    }
    # 画面稳定了才接受拖框
    $script:snap.ready = $true

    # 冻结画面已经盖住屏幕，这时再还原 DSH 就看不到它闪一下。
    # 还原后把焦点交回冻结窗口：这样“上一个前台窗口”是 DSH，
    # 冻结窗口关闭时系统会把焦点自然还给 DSH，不需要事后抢焦点。
    if ($hidden.Count -gt 0) {
      try {
        $restored = Restore-TargetWindows -Hidden $hidden -Focus $focus -RestoreFocus:$restoreFocus
        Write-SnapLog ("restore windows={0} focus={1}" -f $restored, $focus)
        # 趁冻结画面还盖着屏幕，强制 DSH 立刻重绘一遍：
        # Electron 窗口重新显示后第一帧常常是白的，不在这里画掉，画面一关就是白闪。
        foreach ($entry in $hidden) {
          try {
            [SnapDpi]::RedrawWindow([IntPtr]$entry.hwnd, [IntPtr]::Zero, [IntPtr]::Zero, 0x0181) | Out-Null
          } catch { }
        }
        # 等 DWM 把还原后的窗口合成完，否则冻结画面一关会露出白色首帧。
        # 这里必须继续跑消息循环，否则这 200ms 内用户的拖框会卡住。
        try { [SnapDpi]::DwmFlush() | Out-Null } catch { }
        $settleDeadline = [DateTime]::Now.AddMilliseconds(200)
        while ([DateTime]::Now -lt $settleDeadline) {
          [System.Windows.Forms.Application]::DoEvents()
          Start-Sleep -Milliseconds 4
        }
        $result.hidden = @()
        # 标记已还原：后面任何异常都不该再还原一次，否则会重复 SetWindowPos /
        # SetForegroundWindow，把用户刚切过去的焦点抢回来。
        $windowsRestored = $true
      } catch {
        Write-SnapLog ("restore error: " + $_.Exception.Message)
      }
      $form.Activate()
      [System.Windows.Forms.Application]::DoEvents()
    }

    while ($form.Visible) {
      [System.Windows.Forms.Application]::DoEvents()
      Start-Sleep -Milliseconds 1
    }
    $form.Hide()

    # 取消时可选地把整张冻结画面存下来，排查「DSH 有没有被截进去」。
    # 默认关闭：存 16MB PNG 要 ~200ms，会拖慢取消的响应。
    if (-not $script:snap.saved -and $hidden.Count -gt 0 -and $env:DSH_SCREENSHOT_FRAME_DUMP -eq '1') {
      try {
        $dump = Join-Path $env:TEMP 'dsh-print-screen-last-frame.png'
        $script:snap.bitmap.Save($dump, [System.Drawing.Imaging.ImageFormat]::Png)
        Write-SnapLog ("frame dumped: " + $dump)
      } catch {
        Write-SnapLog ("frame dump failed: " + $_.Exception.Message)
      }
    }

    if ($script:snap.saved) { $result.status = 'ok' }
    return $result
  } catch {
    # 出错也要把窗口还原，避免 DSH 一直处于隐藏状态
    if (-not $windowsRestored -and $hidden.Count -gt 0) { Restore-TargetWindows -Hidden $hidden -Focus $focus -RestoreFocus:$restoreFocus | Out-Null }
    # 冻结层也要收起来：主循环平时不跑 DoEvents，窗口留在屏幕上会连 Esc 都收不到
    try { Close-SnapForm } catch { }
    throw
  }
}

$stdin = [Console]::OpenStandardInput()
$stdout = [Console]::Out

# 预热：冻结层第一次 Show + Paint 要 ~200ms（WinForms/GDI 一次性初始化）。
# 现在冻结层是先盖屏幕再抓屏，这 200ms 就是一片全黑，所以必须在启动时
# 在屏幕外把它做掉；顺便把位图缓冲也分配好。
try {
  $null = Copy-ScreenToBuffer
  $warm = Ensure-Form
  $warm.Bounds = New-Object System.Drawing.Rectangle(-32000, -32000, 800, 600)
  $script:snap.shownAt = Get-Date
  $script:snap.painted = $false
  $warm.Show()
  for ($i = 0; $i -lt 30; $i++) {
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 5
  }
  $warm.Hide()
  [System.Windows.Forms.Application]::DoEvents()
  Write-SnapLog ("warm-up done painted={0}" -f $script:snap.painted)
} catch {
  Write-SnapLog ('warm-up failed: ' + $_.Exception.Message)
  # 预热失败也要把窗口收起来，别在屏幕外留一个黑窗
  try { Ensure-Form | ForEach-Object { $_.Hide() } } catch { }
}

# 全局热键：注册在本线程的消息队列上（hWnd = 0），主循环用 PeekMessage 取
# WM_HOTKEY，不需要窗口过程。这样 DSH 没有焦点时（用户在看浏览器、行情软件）
# 快捷键照样能触发截图——渲染层的 keydown 只能在自己窗口有焦点时收到。
# MOD_ALT(1) | MOD_CONTROL(2) | MOD_NOREPEAT(0x4000)，VK '1' = 0x31
$hotkeyRegistered = $false
try {
  $hotkeyRegistered = [SnapDpi]::RegisterHotKey([IntPtr]::Zero, 1, 0x4003, 0x31)
} catch {
  $hotkeyRegistered = $false
}
Write-SnapLog ("helper ready v0.5.2 (cover-first, global hotkey={0})" -f $hotkeyRegistered)
$stdout.WriteLine('ready')
$stdout.Flush()

$msgBuffer = [System.Runtime.InteropServices.Marshal]::AllocHGlobal(64)
$readBuffer = New-Object byte[] 8192
$carry = ''
$pendingRead = $stdin.ReadAsync($readBuffer, 0, $readBuffer.Length)
$running = $true

# 取走队列里所有 WM_HOTKEY（PM_REMOVE = 1），返回取到几次
function Take-Hotkey {
  $count = 0
  while ([SnapDpi]::PeekMessage($script:msgBuffer, [IntPtr]::Zero, 0x0312, 0x0312, 1)) { $count++ }
  return $count
}

while ($running) {
  if ((Take-Hotkey) -gt 0) {
    Write-SnapLog 'hotkey triggered'
    $stdout.WriteLine('hotkey|1')
    $stdout.Flush()
  }

  if (-not $pendingRead.IsCompleted) {
    Start-Sleep -Milliseconds 20
    continue
  }

  $read = $pendingRead.GetAwaiter().GetResult()
  if ($read -le 0) { break }
  $carry += [System.Text.Encoding]::ASCII.GetString($readBuffer, 0, $read)
  $pendingRead = $stdin.ReadAsync($readBuffer, 0, $readBuffer.Length)

  while ($running) {
    $index = $carry.IndexOf("`n")
    if ($index -lt 0) { break }
    $line = $carry.Substring(0, $index).Trim()
    $carry = $carry.Substring($index + 1)
    if ($line -eq '') { continue }
    if ($line -eq 'exit') { $running = $false; break }

    $parts = $line.Split('|')
    if ($parts.Length -lt 4) { continue }
    $id = $parts[0]
    try {
      $hide = $parts[1] -eq '1'
      $delay = [int]$parts[2]
      $outPath = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[3]))
      $processName = 'DeepSeek Harness'
      if ($parts.Length -ge 5 -and $parts[4] -ne '') {
        $processName = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[4]))
      }
      $selfTest = $parts.Length -ge 6 -and $parts[5] -eq '1'
      $result = Invoke-Capture -OutPath $outPath -Hide $hide -DelayMs $delay -OnlyProcess $processName -SelfTest $selfTest
      Write-SnapLog ("request status={0} hide={1}" -f $result.status, $hide)
      # 窗口在抓屏后就已经还原了；这里只记录一下，不做任何抢占，
      # 以免影响用户之后正常切换到别的窗口。
      $stdout.WriteLine("$id|$($result.status)")
      $stdout.Flush()
      if ($result.focus -ne [IntPtr]::Zero) {
        $foreground = Get-ForegroundTitle
        Write-SnapLog ("after close fg len={0}" -f ([string]$foreground).Length)
      }
    } catch {
      $message = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($_.Exception.Message))
      Write-SnapLog ("request error: " + $_.Exception.Message)
      $stdout.WriteLine("$id|error|$message")
    }
    $stdout.Flush()
    # 抓屏期间按下的热键不算数：清掉，避免截完立刻又弹一次
    Take-Hotkey | Out-Null
  }
}

try { [SnapDpi]::UnregisterHotKey([IntPtr]::Zero, 1) | Out-Null } catch { }