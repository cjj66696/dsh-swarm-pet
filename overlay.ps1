param(
  [Parameter(Mandatory = $true)][string]$StateFile,
  [Parameter(Mandatory = $true)][string]$PositionsFile,
  [Parameter(Mandatory = $true)][string]$PidFile,
  [Parameter(Mandatory = $true)][string]$AssetDir
)

$ErrorActionPreference = 'Stop'
$script:Stopped = $false
$script:LogFile = Join-Path (Split-Path -Parent $PidFile) 'overlay.log'
$script:WindowWidth = 256.0
$script:WindowHeight = 268.0
$script:FrameMs = 125

# Card layout inside the (larger, so a rotated sprite is never clipped) window.
$script:BubbleLeft = 28.0
$script:ImageLeft = 40.0
$script:ImageTop = 44.0
$script:NameLeft = 28.0
$script:NameTop = 204.0
# Negative gap lets the sprite image box extend slightly below the work-area
# bottom; the frames themselves have 6-8 DIP of transparent bottom padding,
# so the visible feet end up flush with the taskbar top.
$script:FloorGap = -6.0

# Desktop physics (units: WPF device-independent pixels and seconds).
$script:Gravity = 2350.0
$script:FloorRestitution = 0.56
$script:WallRestitution = 0.62
$script:PetRestitution = 0.78
$script:AirDrag = 0.18
$script:FloorFriction = 4.2
$script:RestSpeed = 30.0
$script:MaxSpeed = 2400.0
$script:ScaleDurationMs = 650
# Collision body: a small circle, 1/3 of the previous 80-DIP radius,
# centered on the 176x184 pet image (center = 40+88 = 128, 44+92 = 136).
$script:BodyRadius = 26.7
$script:BodyCenterX = 128.0
$script:BodyCenterY = 136.0
$script:AngularDamping = 1.6
$script:MaxAngularSpeed = 720.0
$script:WorkArea = $null
$script:PhysicsLastMs = 0
$script:Clock = $null
$script:SoundPools = @{}
$script:SoundRounds = @{}
$script:LastCollideSoundMs = -10000

function Write-OverlayLog([string]$Message) {
  try {
    $line = ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message)
    [System.IO.File]::AppendAllText($script:LogFile, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
  } catch { }
}

function Get-Brush([string]$Hex) {
  return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($Hex)
}

function Initialize-Sounds {
  $dir = Join-Path $AssetDir 'sounds'
  $loaded = @()
  foreach ($soundName in @('click', 'collide')) {
    $path = Join-Path $dir ($soundName + '.wav')
    if (-not (Test-Path -LiteralPath $path)) {
      Write-OverlayLog ('sound missing: ' + $path)
      continue
    }
    $pool = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt 3; $i++) {
      try {
        $player = New-Object System.Media.SoundPlayer($path)
        $player.Load()
        [void]$pool.Add($player)
      } catch {
        Write-OverlayLog ('sound load failed: ' + $path + ' ' + $_.Exception.Message)
        break
      }
    }
    if ($pool.Count -gt 0) {
      $script:SoundPools[$soundName] = $pool
      $script:SoundRounds[$soundName] = 0
      $loaded += $soundName
    }
  }
  if ($loaded.Count -gt 0) {
    Write-OverlayLog ('sounds ready: ' + ($loaded -join ','))
  }
}

function Play-Sound([string]$SoundName) {
  if (-not $script:SoundPools.ContainsKey($SoundName)) { return }
  $pool = $script:SoundPools[$SoundName]
  if ($pool.Count -eq 0) { return }
  $idx = [int]$script:SoundRounds[$SoundName] % $pool.Count
  $script:SoundRounds[$SoundName] = $idx + 1
  try {
    $pool[$idx].Play()
  } catch {
    Write-OverlayLog ('sound play failed: ' + $SoundName + ' ' + $_.Exception.Message)
  }
}

function Play-CollideSound {
  $now = $script:Clock.ElapsedMilliseconds
  if (($now - $script:LastCollideSoundMs) -lt 75) { return }
  $script:LastCollideSoundMs = $now
  Play-Sound 'collide'
}

function Limit-Spin([double]$Value) {
  if ($Value -gt $script:MaxAngularSpeed) { return $script:MaxAngularSpeed }
  if ($Value -lt -$script:MaxAngularSpeed) { return -$script:MaxAngularSpeed }
  return $Value
}

# Single overlay process for this desktop session.
$script:Mutex = New-Object System.Threading.Mutex($false, 'Local\DshSwarmPetOverlay')
$acquired = $false
try { $acquired = $script:Mutex.WaitOne(0, $false) } catch { $acquired = $false }
if (-not $acquired) { exit 0 }

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

$script:WorkArea = [System.Windows.SystemParameters]::WorkArea
$script:Clock = [System.Diagnostics.Stopwatch]::StartNew()

$script:Pets = @{}
$script:Frames = @{}
$script:Positions = @{}
$script:Dismissed = @{}
$script:LastStateText = $null
$script:HostPid = 0
$script:StateMissingSince = 0
$script:CurrentAnim = @{}

# ── persisted positions ───────────────────────────────────────────────────────
if (Test-Path -LiteralPath $PositionsFile) {
  try {
    $raw = [System.IO.File]::ReadAllText($PositionsFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    foreach ($prop in $raw.PSObject.Properties) {
      if ($null -ne $prop.Value) {
        $script:Positions[$prop.Name] = @{ Left = [double]$prop.Value.left; Top = [double]$prop.Value.top }
      }
    }
  } catch {
    Write-OverlayLog ('positions load failed: ' + $_.Exception.Message)
  }
}

function Save-Positions {
  try {
    $out = @{}
    foreach ($id in $script:Pets.Keys) {
      $pet = $script:Pets[$id]
      $out[$id] = @{ left = [double]$pet.Window.Left; top = [double]$pet.Window.Top }
    }
    $json = $out | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($PositionsFile, $json, (New-Object System.Text.UTF8Encoding($false)))
  } catch {
    Write-OverlayLog ('positions save failed: ' + $_.Exception.Message)
  }
}

# ── frame loading / animation mapping ────────────────────────────────────────
function Get-Frames([string]$Anim) {
  if ($script:Frames.ContainsKey($Anim)) {
    $cached = $script:Frames[$Anim]
    if ($null -eq $cached) { return $null }
    return ,$cached
  }
  $dir = Join-Path $AssetDir $Anim
  $files = @()
  if (Test-Path -LiteralPath $dir) {
    $files = @(Get-ChildItem -LiteralPath $dir -Filter 'frame_*.png' -File -ErrorAction SilentlyContinue | Sort-Object Name)
  }
  $list = New-Object 'System.Collections.Generic.List[System.Windows.Media.Imaging.BitmapImage]'
  foreach ($file in $files) {
    try {
      $img = New-Object System.Windows.Media.Imaging.BitmapImage
      $img.BeginInit()
      $img.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
      $img.UriSource = New-Object System.Uri($file.FullName)
      $img.EndInit()
      $img.Freeze()
      $list.Add($img)
    } catch {
      Write-OverlayLog ('frame load failed: ' + $file.FullName + ' ' + $_.Exception.Message)
    }
  }
  if ($list.Count -eq 0) {
    $script:Frames[$Anim] = $null
    return $null
  }
  $arr = $list.ToArray()
  $script:Frames[$Anim] = $arr
  return ,$arr
}

function Get-StatusAnim([string]$Status) {
  switch ($Status) {
    'thinking' { return 'thinking' }
    'working' { return 'working' }
    'waiting' { return 'waiting' }
    'review' { return 'review' }
    'done' { return 'done' }
    'failed' { return 'failed' }
    'aborted' { return 'failed' }
    default { return 'idle' }
  }
}

# ── pet windows ──────────────────────────────────────────────────────────────
function Get-SpawnPosition([string]$Id) {
  $wa = $script:WorkArea
  $minLeft = [double]$wa.Left + 8.0
  $maxLeft = [double]$wa.Right - $script:WindowWidth - 8.0
  if ($maxLeft -lt $minLeft) { $maxLeft = $minLeft }

  $left = $null
  if ($script:Positions.ContainsKey($Id)) {
    # Keep the horizontal preference from a drag; the pet still drops in from above.
    $left = [double]$script:Positions[$Id].Left
    if ($left -lt $minLeft) { $left = $minLeft }
    if ($left -gt $maxLeft) { $left = $maxLeft }
  }
  if ($null -eq $left) {
    $lo = [int][Math]::Floor($minLeft)
    $hi = [int][Math]::Ceiling($maxLeft) + 1
    $left = [double](Get-Random -Minimum $lo -Maximum $hi)
    for ($try = 0; $try -lt 12; $try++) {
      $candidate = [double](Get-Random -Minimum $lo -Maximum $hi)
      $tooClose = $false
      foreach ($other in $script:Pets.Values) {
        if ([Math]::Abs([double]$other.BodyX - $candidate) -lt ($script:WindowWidth * 0.5)) {
          $tooClose = $true
          break
        }
      }
      $left = $candidate
      if (-not $tooClose) { break }
    }
  }

  $drop = [double](Get-Random -Minimum 40 -Maximum 300)
  $top = [double]$wa.Top - $script:WindowHeight - $drop
  return @{ Left = $left; Top = $top }
}

function Invoke-PetClick([string]$Id) {
  $pet = $script:Pets[$Id]
  if ($null -eq $pet) { return }
  $now = $script:Clock.ElapsedMilliseconds
  Write-OverlayLog ('click ' + $Id)
  $pet.ClickUntilMs = $now + 1600
  $pet.ClickBounceStartMs = $now
  $pet.ClickBounceUntilMs = $now + $script:ScaleDurationMs
  $pet.BubbleText.Text = '贴贴！'
  $pet.ManualHold = $false
  Play-Sound 'click'
  if (-not $pet.DragActive) {
    # A little physical hop and spin on click, on top of the scale-bounce animation.
    $pet.VY = [Math]::Max(-950.0, [double]$pet.VY - 360.0)
    if ([Math]::Abs([double]$pet.VX) -lt 30.0) {
      $pet.VX = [double](Get-Random -Minimum -90 -Maximum 91)
    }
    $pet.AngularVelocity = Limit-Spin ([double]$pet.AngularVelocity + [double](Get-Random -Minimum -200 -Maximum 201))
  }
}

function Dismiss-Pet([string]$Id) {
  if ($script:Pets.ContainsKey($Id)) {
    $script:Dismissed[$Id] = $true
    Close-PetWindow $Id
  }
}

function Close-PetWindow([string]$Id) {
  if (-not $script:Pets.ContainsKey($Id)) { return }
  $pet = $script:Pets[$Id]
  $script:Pets.Remove($Id)
  try { $pet.Window.Close() } catch { }
}

function New-PetWindow([object]$Data) {
  $id = [string]$Data.id
  $name = [string]$Data.name
  $status = [string]$Data.status
  $bubble = [string]$Data.bubble

  $window = New-Object System.Windows.Window
  $window.Width = $script:WindowWidth
  $window.Height = $script:WindowHeight
  $window.WindowStyle = [System.Windows.WindowStyle]::None
  $window.AllowsTransparency = $true
  $window.Background = [System.Windows.Media.Brushes]::Transparent
  $window.Topmost = $true
  $window.ShowInTaskbar = $false
  $window.ShowActivated = $false
  $window.ResizeMode = [System.Windows.ResizeMode]::NoResize
  $window.Title = $name
  $window.Tag = $id
  $window.ToolTip = '拖动甩抛 · 滚轮旋转 · 单击弹跳贴贴 · 右键菜单'
  $window.UseLayoutRounding = $true
  $window.SnapsToDevicePixels = $true

  $canvas = New-Object System.Windows.Controls.Canvas
  $canvas.Background = $null

  $bubbleBorder = New-Object System.Windows.Controls.Border
  $bubbleBorder.Width = 200
  $bubbleBorder.Height = 44
  $bubbleBorder.Background = Get-Brush '#F2FFFFFF'
  $bubbleBorder.BorderBrush = Get-Brush '#8FB8FF'
  $bubbleBorder.BorderThickness = New-Object System.Windows.Thickness(1.5)
  $bubbleBorder.CornerRadius = New-Object System.Windows.CornerRadius(13)
  $bubbleBorder.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
  [System.Windows.Controls.Canvas]::SetLeft($bubbleBorder, $script:BubbleLeft)
  [System.Windows.Controls.Canvas]::SetTop($bubbleBorder, 2)

  $bubbleText = New-Object System.Windows.Controls.TextBlock
  $bubbleText.Text = $bubble
  $bubbleText.FontFamily = New-Object System.Windows.Media.FontFamily('Microsoft YaHei UI, Segoe UI')
  $bubbleText.FontSize = 12
  $bubbleText.FontWeight = [System.Windows.FontWeights]::SemiBold
  $bubbleText.Foreground = Get-Brush '#24324D'
  $bubbleText.TextAlignment = [System.Windows.TextAlignment]::Center
  $bubbleText.TextWrapping = [System.Windows.TextWrapping]::Wrap
  $bubbleText.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  $bubbleText.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Stretch
  $bubbleText.MaxHeight = 38
  $bubbleBorder.Child = $bubbleText
  $canvas.Children.Add($bubbleBorder) | Out-Null

  $image = New-Object System.Windows.Controls.Image
  $image.Width = 176
  $image.Height = 184
  $image.Stretch = [System.Windows.Media.Stretch]::Uniform
  $image.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
  $image.VerticalAlignment = [System.Windows.VerticalAlignment]::Bottom
  $image.Cursor = [System.Windows.Input.Cursors]::Hand
  $image.Tag = $id
  $rotateTransform = New-Object System.Windows.Media.RotateTransform(0.0)
  $scaleTransform = New-Object System.Windows.Media.ScaleTransform(1.0, 1.0)
  $transformGroup = New-Object System.Windows.Media.TransformGroup
  $transformGroup.Children.Add($rotateTransform)
  $transformGroup.Children.Add($scaleTransform)
  $image.RenderTransformOrigin = New-Object System.Windows.Point(0.5, 0.5)
  $image.RenderTransform = $transformGroup
  [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($image, [System.Windows.Media.BitmapScalingMode]::HighQuality)
  [System.Windows.Controls.Canvas]::SetLeft($image, $script:ImageLeft)
  [System.Windows.Controls.Canvas]::SetTop($image, $script:ImageTop)
  $canvas.Children.Add($image) | Out-Null

  # Plain name text (no outer frame), lifted a little above the old badge slot.
  $nameText = New-Object System.Windows.Controls.TextBlock
  $nameText.Text = $name
  $nameText.Width = 200
  $nameText.FontFamily = New-Object System.Windows.Media.FontFamily('Microsoft YaHei UI, Segoe UI')
  $nameText.FontSize = 11
  $nameText.FontWeight = [System.Windows.FontWeights]::SemiBold
  $nameText.Foreground = [System.Windows.Media.Brushes]::White
  $nameText.TextAlignment = [System.Windows.TextAlignment]::Center
  $nameText.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
  $shadow = New-Object System.Windows.Media.Effects.DropShadowEffect
  $shadow.Color = [System.Windows.Media.Colors]::Black
  $shadow.BlurRadius = 5
  $shadow.ShadowDepth = 0
  $shadow.Opacity = 0.9
  $nameText.Effect = $shadow
  [System.Windows.Controls.Canvas]::SetLeft($nameText, $script:NameLeft)
  [System.Windows.Controls.Canvas]::SetTop($nameText, $script:NameTop)
  $canvas.Children.Add($nameText) | Out-Null

  # Draw the (rotating) sprite behind the status bubble and name text.
  [void]$canvas.Children.Remove($image)
  $canvas.Children.Insert(0, $image)

  $window.Content = $canvas

  # Drag & click interaction.
  $window.Add_PreviewMouseLeftButtonDown({
    param($sender, $e)
    $win = [System.Windows.Window]$sender
    $petId = [string]$win.Tag
    if (-not $script:Pets.ContainsKey($petId)) { return }
    $pet = $script:Pets[$petId]
    $pet.DragActive = $true
    $pet.DragMoved = $false
    $pet.ManualHold = $false
    $pet.DragStartLeft = $win.Left
    $pet.DragStartTop = $win.Top
    $pet.DragStartPoint = $e.GetPosition($win)
    $pet.BodyX = [double]$win.Left
    $pet.BodyY = [double]$win.Top
    $pet.VX = 0.0
    $pet.VY = 0.0
    $pet.AngularVelocity = 0.0
    $pet.DragVX = 0.0
    $pet.DragVY = 0.0
    $pet.LastDragX = [double]$win.Left
    $pet.LastDragY = [double]$win.Top
    $pet.LastDragMs = $script:Clock.ElapsedMilliseconds
    $pet.Entered = $true
    $pet.ClickBounceStartMs = 0
    $pet.ClickBounceUntilMs = 0
    $pet.ScaleTransform.ScaleX = 1.0
    $pet.ScaleTransform.ScaleY = 1.0
    try { [void]$win.CaptureMouse() } catch { }
    $e.Handled = $true
  })

  $window.Add_PreviewMouseMove({
    param($sender, $e)
    $win = [System.Windows.Window]$sender
    $petId = [string]$win.Tag
    if (-not $script:Pets.ContainsKey($petId)) { return }
    $pet = $script:Pets[$petId]
    if (-not $pet.DragActive) { return }
    if ($e.LeftButton -ne [System.Windows.Input.MouseButtonState]::Pressed) { return }
    $p = $e.GetPosition($win)
    $dx = $p.X - $pet.DragStartPoint.X
    $dy = $p.Y - $pet.DragStartPoint.Y
    if (([Math]::Abs($dx) + [Math]::Abs($dy)) -gt 3) { $pet.DragMoved = $true }
    if ($pet.DragMoved) {
      $win.Left = $pet.DragStartLeft + $dx
      $win.Top = $pet.DragStartTop + $dy
      $nowDrag = $script:Clock.ElapsedMilliseconds
      $elapsedDrag = $nowDrag - $pet.LastDragMs
      if ($elapsedDrag -ge 8) {
        $vxDrag = (([double]$win.Left - [double]$pet.LastDragX) / [double]$elapsedDrag) * 1000.0
        $vyDrag = (([double]$win.Top - [double]$pet.LastDragY) / [double]$elapsedDrag) * 1000.0
        $pet.DragVX = (0.55 * [double]$pet.DragVX) + (0.45 * $vxDrag)
        $pet.DragVY = (0.55 * [double]$pet.DragVY) + (0.45 * $vyDrag)
        $pet.LastDragX = [double]$win.Left
        $pet.LastDragY = [double]$win.Top
        $pet.LastDragMs = $nowDrag
      }
      $pet.BodyX = [double]$win.Left
      $pet.BodyY = [double]$win.Top
    }
    $e.Handled = $true
  })

  $window.Add_PreviewMouseLeftButtonUp({
    param($sender, $e)
    $win = [System.Windows.Window]$sender
    $petId = [string]$win.Tag
    if (-not $script:Pets.ContainsKey($petId)) { return }
    $pet = $script:Pets[$petId]
    if (-not $pet.DragActive) { return }
    $pet.DragActive = $false
    try { $win.ReleaseMouseCapture() } catch { }
    if ($pet.DragMoved) {
      $pet.VX = [Math]::Max(-1600.0, [Math]::Min(1600.0, [double]$pet.DragVX * 0.35))
      $pet.VY = [Math]::Max(-1600.0, [Math]::Min(1600.0, [double]$pet.DragVY * 0.35))
      $pet.BodyX = [double]$win.Left
      $pet.BodyY = [double]$win.Top
      $pet.DragVX = 0.0
      $pet.DragVY = 0.0
      $pet.Entered = $true
      $spin = (([double]$pet.VX / $script:BodyRadius) * 57.2958 * 0.30) + [double](Get-Random -Minimum -70 -Maximum 71)
      $pet.AngularVelocity = Limit-Spin $spin
      $script:Positions[$petId] = @{ Left = [double]$win.Left; Top = [double]$win.Top }
      Save-Positions
    } else {
      Invoke-PetClick $petId
    }
    $e.Handled = $true
  })

  # Mouse wheel rotates the sprite manually (15 degrees per notch).
  $window.Add_PreviewMouseWheel({
    param($sender, $e)
    $win = [System.Windows.Window]$sender
    $petId = [string]$win.Tag
    if (-not $script:Pets.ContainsKey($petId)) { return }
    $pet = $script:Pets[$petId]
    $pet.Angle = ([double]$pet.Angle + (([double]$e.Delta / 120.0) * 15.0)) % 360.0
    $pet.AngularVelocity = 0.0
    # Keep the angle the user chose instead of letting the resting righting
    # spring immediately turn the pet upright again.
    $pet.ManualHold = $true
    $pet.RotateTransform.Angle = $pet.Angle
    $e.Handled = $true
  })

  # Right-click menu.
  $menu = New-Object System.Windows.Controls.ContextMenu
  $itemPet = New-Object System.Windows.Controls.MenuItem
  $itemPet.Header = '贴贴一下'
  $itemPet.Tag = $id
  $itemPet.Add_Click({ param($s, $e) Invoke-PetClick ([string]$s.Tag) })
  $itemClose = New-Object System.Windows.Controls.MenuItem
  $itemClose.Header = '关闭这只鱼'
  $itemClose.Tag = $id
  $itemClose.Add_Click({ param($s, $e) Dismiss-Pet ([string]$s.Tag) })
  $menu.Items.Add($itemPet) | Out-Null
  $menu.Items.Add($itemClose) | Out-Null
  $window.ContextMenu = $menu

  # New pets always drop in from above the screen; a saved Left is kept as x preference.
  $spawn = Get-SpawnPosition $id
  $window.Left = [double]$spawn.Left
  $window.Top = [double]$spawn.Top

  $petState = @{
    Id = $id
    Window = $window
    Image = $image
    BubbleText = $bubbleText
    NameText = $nameText
    ScaleTransform = $scaleTransform
    RotateTransform = $rotateTransform
    Name = $name
    Status = $status
    Bubble = $bubble
    CurrentAnim = ''
    AnimStartMs = $script:Clock.ElapsedMilliseconds
    FrameIndex = -1
    ClickUntilMs = 0
    ClickBounceStartMs = 0
    ClickBounceUntilMs = 0
    DragActive = $false
    DragMoved = $false
    DragStartLeft = 0.0
    DragStartTop = 0.0
    DragStartPoint = $null
    BodyX = [double]$spawn.Left
    BodyY = [double]$spawn.Top
    VX = [double](Get-Random -Minimum -45 -Maximum 46)
    VY = 0.0
    Angle = [double](Get-Random -Minimum -12 -Maximum 13)
    AngularVelocity = [double](Get-Random -Minimum -90 -Maximum 91)
    ManualHold = $false
    Entered = $false
    DragVX = 0.0
    DragVY = 0.0
    LastDragX = [double]$spawn.Left
    LastDragY = [double]$spawn.Top
    LastDragMs = $script:Clock.ElapsedMilliseconds
  }
  $script:Pets[$id] = $petState

  try {
    $window.Show()
    $frames = Get-Frames (Get-StatusAnim $status)
    if ($null -ne $frames -and $frames.Count -gt 0) {
      $image.Source = $frames[0]
      $petState.FrameIndex = 0
    }
  } catch {
    Write-OverlayLog ('show pet failed: ' + $_.Exception.Message)
  }
}

function Update-Pet([object]$Data) {
  $id = [string]$Data.id
  if (-not $script:Pets.ContainsKey($id)) {
    New-PetWindow $Data
    return
  }
  $pet = $script:Pets[$id]
  $name = [string]$Data.name
  $status = [string]$Data.status
  $bubble = [string]$Data.bubble
  if ($pet.Name -ne $name) {
    $pet.Name = $name
    $pet.NameText.Text = $name
    $pet.Window.Title = $name
  }
  $changed = ($pet.Status -ne $status) -or ($pet.Bubble -ne $bubble)
  $pet.Status = $status
  $pet.Bubble = $bubble
  if ($changed -and ($script:Clock.ElapsedMilliseconds -ge $pet.ClickUntilMs)) {
    $pet.BubbleText.Text = $bubble
  }
}

# ── state polling ────────────────────────────────────────────────────────────
function Refresh-State {
  if ($script:Stopped) { return }
  if (-not (Test-Path -LiteralPath $StateFile)) {
    if ($script:StateMissingSince -eq 0) { $script:StateMissingSince = $script:Clock.ElapsedMilliseconds }
    if (($script:Clock.ElapsedMilliseconds - $script:StateMissingSince) -gt 12000) { Stop-Overlay }
    return
  }
  $script:StateMissingSince = 0
  try {
    $text = [System.IO.File]::ReadAllText($StateFile, [System.Text.Encoding]::UTF8)
  } catch {
    return
  }
  if ($text -eq $script:LastStateText) { return }
  $script:LastStateText = $text
  try {
    $data = $text | ConvertFrom-Json
  } catch {
    return
  }
  if ($null -eq $data) { return }
  if ($data.shutdown -eq $true) { Stop-Overlay; return }
  if ($null -ne $data.hostPid) { $script:HostPid = [int]$data.hostPid }

  $statePets = @{}
  foreach ($p in @($data.pets)) {
    if ($null -ne $p) { $statePets[[string]$p.id] = $p }
  }

  # Dismissed pets come back only when a later state omits their id completely.
  foreach ($id in @($script:Dismissed.Keys)) {
    if (-not $statePets.ContainsKey($id)) { $script:Dismissed.Remove($id) }
  }

  foreach ($id in @($script:Pets.Keys)) {
    if (-not $statePets.ContainsKey($id)) {
      Close-PetWindow $id
    }
  }

  foreach ($p in @($data.pets)) {
    if ($null -eq $p) { continue }
    $id = [string]$p.id
    if ($script:Dismissed.ContainsKey($id)) { continue }
    Update-Pet $p
  }
}

function Test-HostAlive {
  if ($script:Stopped) { return }
  if ($script:HostPid -le 0) { return }
  try {
    $null = [System.Diagnostics.Process]::GetProcessById($script:HostPid)
  } catch {
    Write-OverlayLog ('host process is gone; closing overlay')
    Stop-Overlay
  }
}

# ── animation loop ───────────────────────────────────────────────────────────
function Update-Animations {
  if ($script:Stopped) { return }
  $now = $script:Clock.ElapsedMilliseconds
  foreach ($id in @($script:Pets.Keys)) {
    if (-not $script:Pets.ContainsKey($id)) { continue }
    $pet = $script:Pets[$id]
    $clickActive = ($pet.ClickUntilMs -gt 0) -and ($now -lt $pet.ClickUntilMs)
    if ($pet.ClickUntilMs -gt 0 -and -not $clickActive) {
      $pet.ClickUntilMs = 0
      $pet.BubbleText.Text = $pet.Bubble
    }
    $anim = if ($clickActive) { 'click' } else { Get-StatusAnim $pet.Status }
    if ($anim -ne $pet.CurrentAnim) {
      $pet.CurrentAnim = $anim
      $pet.AnimStartMs = $now
      $pet.FrameIndex = -1
    }
    $frames = Get-Frames $anim
    if ($null -eq $frames) { continue }
    $index = [int](($now - $pet.AnimStartMs) / $script:FrameMs) % $frames.Count
    if ($index -ne $pet.FrameIndex) {
      $pet.FrameIndex = $index
      $pet.Image.Source = $frames[$index]
    }
  }
}

# ── physics loop ─────────────────────────────────────────────────────────────
function Update-Physics {
  if ($script:Stopped) { return }
  $now = $script:Clock.ElapsedMilliseconds
  if ($script:PhysicsLastMs -le 0) { $script:PhysicsLastMs = $now; return }
  $dt = [double]($now - $script:PhysicsLastMs) / 1000.0
  $script:PhysicsLastMs = $now
  if ($dt -le 0.0) { return }
  if ($dt -gt 0.05) { $dt = 0.05 }

  $wa = $script:WorkArea
  # Screen boundaries keep the visible pet card on screen. The small circular
  # collider is used for pet-vs-pet physics; using it as the screen boundary
  # too would let the sprite sink mostly off-screen.
  $leftBound = [double]$wa.Left + 4.0
  $rightBound = [double]$wa.Right - $script:WindowWidth - 4.0
  $topBound = [double]$wa.Top
  # Rest the sprite's visible feet on the taskbar top. The PNG frames already
  # contain 6-8 DIP of transparent bottom padding, so FloorGap is negative and
  # the transparent lower margin of the enlarged window may extend off-screen.
  $floorBound = [double]$wa.Bottom - ($script:ImageTop + 184.0 + $script:FloorGap)
  if ($rightBound -lt $leftBound) { $rightBound = $leftBound }
  if ($floorBound -lt $topBound) { $floorBound = $topBound }

  $air = [Math]::Exp(-$script:AirDrag * $dt)
  $floorDamp = [Math]::Exp(-$script:FloorFriction * $dt)
  $spinDamp = [Math]::Exp(-$script:AngularDamping * $dt)

  # Gravity, integration, and collisions with the screen edges.
  foreach ($id in @($script:Pets.Keys)) {
    if (-not $script:Pets.ContainsKey($id)) { continue }
    $pet = $script:Pets[$id]

    if ($pet.DragActive) {
      $pet.BodyX = [double]$pet.Window.Left
      $pet.BodyY = [double]$pet.Window.Top
      $pet.VX = 0.0
      $pet.VY = 0.0
      $pet.AngularVelocity = 0.0
      $pet.Entered = $true
      continue
    }

    $pet.VY = [double]$pet.VY + ($script:Gravity * $dt)
    $pet.VX = [double]$pet.VX * $air
    $pet.VY = [double]$pet.VY * $air
    if ([double]$pet.VX -gt $script:MaxSpeed) { $pet.VX = $script:MaxSpeed }
    elseif ([double]$pet.VX -lt -$script:MaxSpeed) { $pet.VX = -$script:MaxSpeed }
    if ([double]$pet.VY -gt $script:MaxSpeed) { $pet.VY = $script:MaxSpeed }
    elseif ([double]$pet.VY -lt -$script:MaxSpeed) { $pet.VY = -$script:MaxSpeed }

    $pet.BodyX = [double]$pet.BodyX + ([double]$pet.VX * $dt)
    $pet.BodyY = [double]$pet.BodyY + ([double]$pet.VY * $dt)

    # Free rotation: integrate the angle and damp the spin over time.
    $pet.Angle = ([double]$pet.Angle + ([double]$pet.AngularVelocity * $dt)) % 360.0
    $pet.AngularVelocity = [double]$pet.AngularVelocity * $spinDamp
    if ([Math]::Abs([double]$pet.AngularVelocity) -lt 0.5) { $pet.AngularVelocity = 0.0 }
    if ([double]$pet.AngularVelocity -gt $script:MaxAngularSpeed) { $pet.AngularVelocity = $script:MaxAngularSpeed }
    elseif ([double]$pet.AngularVelocity -lt -$script:MaxAngularSpeed) { $pet.AngularVelocity = -$script:MaxAngularSpeed }

    if (-not $pet.Entered) {
      if ([double]$pet.BodyY -ge $topBound) { $pet.Entered = $true }
    } elseif ([double]$pet.BodyY -lt $topBound) {
      $pet.BodyY = $topBound
      if ([double]$pet.VY -lt 0.0) {
        $impact = [Math]::Abs([double]$pet.VY)
        $pet.VY = -[double]$pet.VY * $script:WallRestitution
        if ([Math]::Abs([double]$pet.VY) -lt $script:RestSpeed) { $pet.VY = 0.0 }
        if ($impact -gt 180.0) {
          Play-CollideSound
          $pet.AngularVelocity = Limit-Spin ([double]$pet.AngularVelocity + [double](Get-Random -Minimum -70 -Maximum 71))
        }
      }
    }

    if ([double]$pet.BodyX -lt $leftBound) {
      $pet.BodyX = $leftBound
      if ([double]$pet.VX -lt 0.0) {
        $impact = [Math]::Abs([double]$pet.VX)
        $pet.VX = -[double]$pet.VX * $script:WallRestitution
        if ([Math]::Abs([double]$pet.VX) -lt $script:RestSpeed) { $pet.VX = 0.0 }
        if ($impact -gt 180.0) {
          Play-CollideSound
          $pet.AngularVelocity = Limit-Spin ([double]$pet.AngularVelocity + ([double]$pet.VY * 0.12) + [double](Get-Random -Minimum -80 -Maximum 81))
        }
      }
    } elseif ([double]$pet.BodyX -gt $rightBound) {
      $pet.BodyX = $rightBound
      if ([double]$pet.VX -gt 0.0) {
        $impact = [Math]::Abs([double]$pet.VX)
        $pet.VX = -[double]$pet.VX * $script:WallRestitution
        if ([Math]::Abs([double]$pet.VX) -lt $script:RestSpeed) { $pet.VX = 0.0 }
        if ($impact -gt 180.0) {
          Play-CollideSound
          $pet.AngularVelocity = Limit-Spin ([double]$pet.AngularVelocity + ([double]$pet.VY * 0.12) + [double](Get-Random -Minimum -80 -Maximum 81))
        }
      }
    }

    if ([double]$pet.BodyY -gt $floorBound) {
      $pet.BodyY = $floorBound
      if ([double]$pet.VY -gt 0.0) {
        $impact = [double]$pet.VY
        if ($impact -lt 90.0) { $pet.VY = 0.0 }
        else {
          $pet.VY = -$impact * $script:FloorRestitution
          if ($impact -gt 220.0) {
            Play-CollideSound
            $pet.AngularVelocity = Limit-Spin ([double]$pet.AngularVelocity + ([double]$pet.VX * 0.35) + [double](Get-Random -Minimum -90 -Maximum 91))
          }
        }
      }
      if ([Math]::Abs([double]$pet.VY) -lt 60.0) {
        $pet.VX = [double]$pet.VX * $floorDamp
        if ([Math]::Abs([double]$pet.VX) -lt 8.0) { $pet.VX = 0.0 }
        $pet.AngularVelocity = [double]$pet.AngularVelocity * $floorDamp
        if ([Math]::Abs([double]$pet.AngularVelocity) -lt 8.0) { $pet.AngularVelocity = 0.0 }
      }
    }

    # Settle upright (like a roly-poly toy) once the pet is resting on the
    # floor and its spin has slowed down. Rotation still happens freely while
    # falling, bouncing, colliding, clicking or being thrown; a mouse-wheel
    # rotation sets ManualHold so the user's chosen angle is kept.
    if (-not $pet.ManualHold -and [double]$pet.BodyY -ge ($floorBound - 0.8) -and [Math]::Abs([double]$pet.VY) -lt 60.0 -and [Math]::Abs([double]$pet.AngularVelocity) -lt 55.0) {
      $targetAngle = [Math]::Round([double]$pet.Angle / 360.0) * 360.0
      $angleError = $targetAngle - [double]$pet.Angle
      if ([Math]::Abs($angleError) -lt 0.25) {
        $pet.Angle = $targetAngle
        $pet.AngularVelocity = 0.0
      } else {
        $pet.Angle = [double]$pet.Angle + ($angleError * [Math]::Min(1.0, 7.0 * $dt))
        $pet.AngularVelocity = [double]$pet.AngularVelocity * [Math]::Exp(-6.0 * $dt)
      }
    }
  }

  # Pairwise elastic collisions. Equal masses; a dragged pet is kinematic.
  $ids = @($script:Pets.Keys)
  $count = $ids.Count
  for ($i = 0; $i -lt $count; $i++) {
    if (-not $script:Pets.ContainsKey($ids[$i])) { continue }
    $a = $script:Pets[$ids[$i]]
    for ($j = $i + 1; $j -lt $count; $j++) {
      if (-not $script:Pets.ContainsKey($ids[$j])) { continue }
      $b = $script:Pets[$ids[$j]]
      # Circle-vs-circle collision using the smaller body centered on the image.
      $dx = [double]$b.BodyX - [double]$a.BodyX
      $dy = [double]$b.BodyY - [double]$a.BodyY
      $minDist = $script:BodyRadius * 2.0
      $distSq = ($dx * $dx) + ($dy * $dy)
      if ($distSq -ge ($minDist * $minDist)) { continue }

      if ($distSq -lt 0.0001) {
        # Perfectly coincident centers: resolve straight upward.
        $dist = 0.0
        $nx = 0.0
        $ny = -1.0
        $overlap = $minDist
      } else {
        $dist = [Math]::Sqrt($distSq)
        $nx = $dx / $dist
        $ny = $dy / $dist
        $overlap = $minDist - $dist
      }

      $invA = if ($a.DragActive) { 0.0 } else { 1.0 }
      $invB = if ($b.DragActive) { 0.0 } else { 1.0 }
      $invSum = $invA + $invB
      if ($invSum -le 0.0) { continue }

      $shareA = $invA / $invSum
      $shareB = $invB / $invSum
      $a.BodyX = [double]$a.BodyX - ($nx * $overlap * $shareA)
      $a.BodyY = [double]$a.BodyY - ($ny * $overlap * $shareA)
      $b.BodyX = [double]$b.BodyX + ($nx * $overlap * $shareB)
      $b.BodyY = [double]$b.BodyY + ($ny * $overlap * $shareB)

      $rv = (([double]$b.VX - [double]$a.VX) * $nx) + (([double]$b.VY - [double]$a.VY) * $ny)
      if ($rv -lt 0.0) {
        $impulse = -(1.0 + $script:PetRestitution) * $rv / $invSum
        $a.VX = [double]$a.VX - ($impulse * $invA * $nx)
        $a.VY = [double]$a.VY - ($impulse * $invA * $ny)
        $b.VX = [double]$b.VX + ($impulse * $invB * $nx)
        $b.VY = [double]$b.VY + ($impulse * $invB * $ny)

        # Tangential relative speed transfers into opposite spin (visual angular momentum).
        $tx = -$ny
        $ty = $nx
        $tangentRel = (([double]$b.VX - [double]$a.VX) * $tx) + (([double]$b.VY - [double]$a.VY) * $ty)
        $spinTransfer = $tangentRel * 0.6
        $a.AngularVelocity = Limit-Spin ([double]$a.AngularVelocity - $spinTransfer)
        $b.AngularVelocity = Limit-Spin ([double]$b.AngularVelocity + $spinTransfer)

        if ([Math]::Abs($rv) -gt 160.0) { Play-CollideSound }
      }
    }
  }

  # Publish simulated positions to the windows and run the click scale bounce.
  foreach ($id in @($script:Pets.Keys)) {
    if (-not $script:Pets.ContainsKey($id)) { continue }
    $pet = $script:Pets[$id]

    if ($pet.Entered) {
      if ([double]$pet.BodyY -lt $topBound) { $pet.BodyY = $topBound }
      if ([double]$pet.BodyY -gt $floorBound) { $pet.BodyY = $floorBound }
    }
    if ([double]$pet.BodyX -lt $leftBound) { $pet.BodyX = $leftBound }
    if ([double]$pet.BodyX -gt $rightBound) { $pet.BodyX = $rightBound }

    if (-not $pet.DragActive) {
      $newLeft = [double]$pet.BodyX
      $newTop = [double]$pet.BodyY
      if ([Math]::Abs([double]$pet.Window.Left - $newLeft) -gt 0.01) { $pet.Window.Left = $newLeft }
      if ([Math]::Abs([double]$pet.Window.Top - $newTop) -gt 0.01) { $pet.Window.Top = $newTop }
    }

    $angle = [double]$pet.Angle
    if ([Math]::Abs([double]$pet.RotateTransform.Angle - $angle) -gt 0.02) {
      $pet.RotateTransform.Angle = $angle
    }

    if ($pet.ClickBounceUntilMs -gt 0) {
      if ($now -lt $pet.ClickBounceUntilMs) {
        $span = [double]($pet.ClickBounceUntilMs - $pet.ClickBounceStartMs)
        if ($span -le 0.0) { $span = 1.0 }
        $t = [double]($now - $pet.ClickBounceStartMs) / $span
        if ($t -lt 0.0) { $t = 0.0 }
        if ($t -gt 1.0) { $t = 1.0 }
        $scale = 1.0 + (0.18 * [Math]::Sin(2.0 * [Math]::PI * $t) * [Math]::Pow(1.0 - $t, 1.3))
        if ([Math]::Abs([double]$pet.ScaleTransform.ScaleX - $scale) -gt 0.002) {
          $pet.ScaleTransform.ScaleX = $scale
          $pet.ScaleTransform.ScaleY = $scale
        }
      } else {
        $pet.ScaleTransform.ScaleX = 1.0
        $pet.ScaleTransform.ScaleY = 1.0
        $pet.ClickBounceStartMs = 0
        $pet.ClickBounceUntilMs = 0
      }
    }
  }
}

function Stop-Overlay {
  if ($script:Stopped) { return }
  $script:Stopped = $true
  try { if ($script:StateTimer) { $script:StateTimer.Stop() } } catch { }
  try { if ($script:AnimTimer) { $script:AnimTimer.Stop() } } catch { }
  try { if ($script:PhysicsTimer) { $script:PhysicsTimer.Stop() } } catch { }
  try { if ($script:HostTimer) { $script:HostTimer.Stop() } } catch { }
  foreach ($id in @($script:Pets.Keys)) {
    try { $script:Pets[$id].Window.Close() } catch { }
  }
  $script:Pets.Clear()
  try { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue } catch { }
  Write-OverlayLog 'overlay stopped'
  try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown() } catch { }
}

# ── start ────────────────────────────────────────────────────────────────────
try {
  [System.IO.File]::WriteAllText($PidFile, [string]$PID)
  Write-OverlayLog ('overlay started pid=' + $PID + ' powershell=' + $PSVersionTable.PSVersion.ToString())
} catch {
  Write-OverlayLog ('pid file write failed: ' + $_.Exception.Message)
}

Initialize-Sounds

$script:StateTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:StateTimer.Interval = [TimeSpan]::FromMilliseconds(300)
$script:StateTimer.Add_Tick({
  try { Refresh-State } catch { Write-OverlayLog ('state tick failed: ' + $_.Exception.Message) }
})

$script:AnimTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:AnimTimer.Interval = [TimeSpan]::FromMilliseconds(125)
$script:AnimTimer.Add_Tick({
  try { Update-Animations } catch { Write-OverlayLog ('anim tick failed: ' + $_.Exception.Message) }
})

$script:PhysicsLastMs = $script:Clock.ElapsedMilliseconds
$script:PhysicsTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:PhysicsTimer.Interval = [TimeSpan]::FromMilliseconds(30)
$script:PhysicsTimer.Add_Tick({
  try { Update-Physics } catch { Write-OverlayLog ('physics tick failed: ' + $_.Exception.Message) }
})

$script:HostTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:HostTimer.Interval = [TimeSpan]::FromMilliseconds(4000)
$script:HostTimer.Add_Tick({
  try { Test-HostAlive } catch { }
})

try {
  Refresh-State
  $script:StateTimer.Start()
  $script:AnimTimer.Start()
  $script:PhysicsTimer.Start()
  $script:HostTimer.Start()
  [System.Windows.Threading.Dispatcher]::Run()
} catch {
  Write-OverlayLog ('overlay crashed: ' + $_.Exception.ToString())
  try { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue } catch { }
  exit 1
} finally {
  try { $script:Mutex.ReleaseMutex() } catch { }
  try { $script:Mutex.Dispose() } catch { }
}
