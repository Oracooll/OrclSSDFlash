#Requires -Version 5.1
# OrclSSDFlash GUI. Long-running work runs in a background runspace and reports
# back through a ConcurrentQueue that a DispatcherTimer drains on the UI thread.
param(
    # Render the window to a PNG instead of showing it (used for screenshots/tests).
    [string]$RenderPreview,
    # With -RenderPreview: select this disk number first so the layout preview is drawn.
    [int]$PreviewDisk = -1,
    [ValidateSet("Light", "Dark", "System")][string]$PreviewTheme = "Light",
    [ValidateSet("EN","BG")][string]$PreviewLanguage = "EN",
    [switch]$PreviewExpert
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

$AppVersion = '2.0.0'
# The exe passes the engine source in $OrclModuleText (nothing is read from disk); when run as a
# plain script during development the module file next to this script is used.
$ModuleText = if (Get-Variable -Name OrclModuleText -ValueOnly -ErrorAction SilentlyContinue) { $OrclModuleText }
else {
    $engine = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'FlashEngine.psm1'))
    $parts = foreach ($file in Get-ChildItem (Join-Path $PSScriptRoot 'Engine') -Filter '*.ps1' -File | Sort-Object Name) {
        [IO.File]::ReadAllText($file.FullName)
    }
    $engine.Substring(0,$engine.IndexOf('# BEGIN ENGINE EXTENSIONS')) + ($parts -join "`n") + "`n" + $engine.Substring($engine.IndexOf('# END ENGINE EXTENSIONS'))
}
$ImportEngine = 'param($Text) New-Module -Name FlashEngine -ScriptBlock ([scriptblock]::Create($Text)) | Import-Module -Force -Global'
& ([scriptblock]::Create($ImportEngine)) $ModuleText

if (-not $RenderPreview -and -not (Test-OrclAdmin)) {
    if (-not $PSCommandPath) {
        [Windows.MessageBox]::Show('OrclSSDFlash needs administrator rights to write to disks.', 'OrclSSDFlash', 'OK', 'Warning') | Out-Null
        return
    }
    try {
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"")
    }
    catch {
        [Windows.MessageBox]::Show('OrclSSDFlash needs administrator rights to write to disks.', 'OrclSSDFlash', 'OK', 'Warning') | Out-Null
    }
    return
}

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="OrclSSDFlash" Width="1000" Height="1040" MinWidth="840" MinHeight="680"
        WindowStartupLocation="CenterScreen" Background="{DynamicResource CanvasBrush}" Foreground="{DynamicResource InkBrush}"
        FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True">
  <Window.Resources>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="{DynamicResource CardBrush}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource EdgeBrush}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="8"/>
      <Setter Property="Padding" Value="14,12"/>
      <Setter Property="Margin" Value="0,0,0,10"/>
    </Style>
    <Style x:Key="StepNum" TargetType="Border">
      <Setter Property="Width" Value="24"/>
      <Setter Property="Height" Value="24"/>
      <Setter Property="CornerRadius" Value="12"/>
      <Setter Property="Background" Value="#2563EB"/>
      <Setter Property="Margin" Value="0,0,10,0"/>
    </Style>
    <Style x:Key="StepTitle" TargetType="TextBlock">
      <Setter Property="FontSize" Value="15"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
      <Setter Property="Foreground" Value="{DynamicResource InkBrush}"/>
    </Style>
    <Style x:Key="Hint" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{DynamicResource HintBrush}"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{DynamicResource InkBrush}"/>
      <Setter Property="Margin" Value="0,4,22,4"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>
    <Style TargetType="Expander"><Setter Property="Foreground" Value="{DynamicResource InkBrush}"/></Style>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="12,5"/>
      <Setter Property="MinWidth" Value="88"/>
      <Setter Property="Margin" Value="6,0,0,0"/>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Padding" Value="4,3"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>

    <Style x:Key="Primary" TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Background" Value="#DC2626"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="22,8"/>
      <Setter Property="Margin" Value="8,0,0,0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Background" Value="#B91C1C"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="bd" Property="Background" Value="#D1D5DB"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Link" TargetType="Button">
      <Setter Property="Foreground" Value="#93C5FD"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="16,0,0,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <TextBlock Text="{TemplateBinding Content}" TextDecorations="Underline" Foreground="{TemplateBinding Foreground}"/>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <DockPanel Background="{DynamicResource CanvasBrush}">
    <Border DockPanel.Dock="Top" Background="#111827" Padding="20,14">
      <DockPanel>
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <ComboBox x:Name="UiLanguage" Width="56" Margin="0,0,6,0" VerticalAlignment="Center" AutomationProperties.Name="Language" ToolTip="Language / EN or BG">
            <ComboBoxItem Content="EN"/><ComboBoxItem Content="BG"/>
          </ComboBox>
          <ComboBox x:Name="Theme" Width="88" Margin="0,0,12,0" VerticalAlignment="Center" AutomationProperties.Name="Color theme" ToolTip="Color theme">
            <ComboBoxItem Tag="System" Content="System"/><ComboBoxItem Tag="Light" Content="Light"/><ComboBoxItem Tag="Dark" Content="Dark"/>
          </ComboBox>
          <CheckBox x:Name="Expert" Content="Expert" VerticalAlignment="Center" Foreground="White" Margin="0,0,6,0" ToolTip="Show deployment options and open the technical console"/>
          <Button x:Name="GetImage" Style="{StaticResource Link}" Content="Find / download recovery image"/>
          <Button x:Name="OpenLogs" Style="{StaticResource Link}" Content="Logs"/>
          <Button x:Name="Help" Style="{StaticResource Link}" Content="Help"/>
        </StackPanel>
        <StackPanel>
          <TextBlock x:Name="AppTitle" Text="OrclSSDFlash" Foreground="White" FontSize="20" FontWeight="Bold"/>
          <TextBlock Text="Surface recovery for NVMe drives" Foreground="#B6C7DF" TextTrimming="CharacterEllipsis"/>
        </StackPanel>
      </DockPanel>
    </Border>

    <Border DockPanel.Dock="Bottom" Background="{DynamicResource CardBrush}" BorderBrush="{DynamicResource EdgeBrush}" BorderThickness="0,1,0,0" Padding="18,12">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel VerticalAlignment="Center" Margin="0,0,12,0">
          <DockPanel>
            <TextBlock x:Name="Elapsed" DockPanel.Dock="Right" Foreground="{DynamicResource HintBrush}"/>
            <TextBlock x:Name="Status" Text="Ready." ToolTip="{Binding Text, RelativeSource={RelativeSource Self}}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
          </DockPanel>
          <ProgressBar x:Name="Progress" Height="10" Margin="0,6,0,0" Minimum="0" Maximum="100" Foreground="#2563EB"/>
        </StackPanel>
        <StackPanel Grid.Column="1" Orientation="Horizontal">
          <Button x:Name="Cancel" Content="Cancel" IsEnabled="False"/>
          <Button x:Name="DryRun" Content="Dry run" ToolTip="Check prerequisites and preview commands without writing to the disk."/><Button x:Name="Flash" Style="{StaticResource Primary}" Content="Erase and Flash SSD" IsEnabled="False"/>
        </StackPanel>
      </Grid>
    </Border>

    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
    <Grid Margin="18,14,18,12">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <!-- Step 1: image -->
      <Border Style="{StaticResource Card}">
        <StackPanel>
          <StackPanel Orientation="Horizontal" Margin="0,0,0,10">
            <Border Style="{StaticResource StepNum}"><TextBlock Text="1" Foreground="White" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <TextBlock Style="{StaticResource StepTitle}" Text="Recovery image"/>
          </StackPanel>
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="90"/>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <TextBlock Text="Device" VerticalAlignment="Center" Margin="0,0,0,8"/>
            <ComboBox x:Name="DeviceProfile" Grid.Column="1" Width="360" HorizontalAlignment="Left" SelectedIndex="0" Margin="0,0,0,8">
              <ComboBoxItem Tag="arm64" Content="Surface Laptop 7 (Snapdragon X, ARM64)"/>
              <ComboBoxItem Tag="" Content="Other Surface model (no architecture check)"/>
            </ComboBox>

            <TextBlock Grid.Row="1" Text="Image" VerticalAlignment="Center"/>
            <TextBox x:Name="ImagePath" Grid.Row="1" Grid.Column="1" ToolTip="Surface recovery .zip, its extracted folder, or install.wim / .swm / .esd"/>
            <StackPanel Grid.Row="1" Grid.Column="2" Grid.ColumnSpan="2" Orientation="Horizontal">
              <Button x:Name="FindImage" Content="Find / Download..." FontWeight="SemiBold"/>
              <Button x:Name="BrowseFile" Content="Browse..."/>
              <Button x:Name="BrowseFolder" Content="Folder..."/>
            </StackPanel>

            <TextBlock Grid.Row="2" Text="Work folder" VerticalAlignment="Center" Margin="0,8,0,0"/>
            <TextBox x:Name="WorkDir" Grid.Row="2" Grid.Column="1" Margin="0,8,0,0" ToolTip="Where the ZIP is extracted. Needs about 20 GB free. Avoid OneDrive folders."/>
            <Button x:Name="BrowseWork" Grid.Row="2" Grid.Column="2" Content="Change..." Margin="6,8,0,0" HorizontalAlignment="Left"/>
            <TextBlock x:Name="WorkFree" Grid.Row="2" Grid.Column="3" Style="{StaticResource Hint}" VerticalAlignment="Center" Margin="10,8,0,0"/>

            <TextBlock Grid.Row="3" Text="Edition" VerticalAlignment="Center" Margin="0,8,0,0"/>
            <DockPanel Grid.Row="3" Grid.Column="1" Grid.ColumnSpan="3" Margin="0,8,0,0">
              <Button x:Name="Prepare" DockPanel.Dock="Right" Content="Load image" IsEnabled="False"/>
              <ComboBox x:Name="Editions" Width="360" DisplayMemberPath="Label" IsEnabled="False"/>
              <TextBlock x:Name="ImageInfo" Style="{StaticResource Hint}" VerticalAlignment="Center" Margin="10,0,0,0"
                         Text="Pick an image, then click Load image."/>
            </DockPanel>
          </Grid>
        </StackPanel>
      </Border>

      <!-- Step 2: disk -->
      <Border Grid.Row="1" Style="{StaticResource Card}">
        <StackPanel>
          <DockPanel Margin="0,0,0,10">
            <Button x:Name="Diagnostics" DockPanel.Dock="Right" Content="Health" ToolTip="Check reported health and optionally read three samples from the selected SSD." IsEnabled="False"/>
            <Button x:Name="Refresh" DockPanel.Dock="Right" Content="Refresh"/>
            <WrapPanel x:Name="LayoutLegend" DockPanel.Dock="Right" VerticalAlignment="Center" Margin="0,0,12,0"/>
            <StackPanel Orientation="Horizontal">
              <Border Style="{StaticResource StepNum}"><TextBlock Text="2" Foreground="White" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
              <TextBlock Style="{StaticResource StepTitle}" Text="Target SSD"/>
            </StackPanel>
          </DockPanel>
          <ScrollViewer MaxHeight="250" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
            <StackPanel x:Name="DiskRows"/>
          </ScrollViewer>
          <StackPanel x:Name="AfterHost" Margin="0,4,0,0"/>
          <TextBlock x:Name="DiskHint" Style="{StaticResource Hint}" Margin="0,4,0,0"
                     Text="Select a disk by clicking its row or pressing Space. Check the model, capacity and serial before erasing." TextTrimming="CharacterEllipsis" TextWrapping="NoWrap"/>
        </StackPanel>
      </Border>
      <!-- Step 3: options and confirmation -->
      <Border Grid.Row="2" Style="{StaticResource Card}">
        <StackPanel>
          <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
            <Border Style="{StaticResource StepNum}"><TextBlock Text="3" Foreground="White" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <TextBlock Style="{StaticResource StepTitle}" Text="Options and confirm"/>
          </StackPanel>
          <WrapPanel>
            <CheckBox x:Name="TakeOffline" Content="Take SSD offline after writing" IsChecked="True"/>
            <CheckBox x:Name="Verify" Content="Verify files while applying (slower)"/>
            <CheckBox x:Name="CleanupOnExit" Content="Delete extracted files when closing" IsChecked="True"/>
          </WrapPanel>
          <Expander x:Name="Advanced" Header="Deployment options" Margin="0,4,0,0">
            <StackPanel Margin="18,6,0,0">
              <StackPanel Orientation="Horizontal" Margin="0,0,0,4">
                <TextBlock Text="Recovery (WinRE) partition size, MB:" VerticalAlignment="Center"/>
                <TextBox x:Name="RecoverySize" Width="70" Text="1024" Margin="8,0,0,0"/>
                <TextBlock Style="{StaticResource Hint}" Text="600 - 16384" VerticalAlignment="Center" Margin="8,0,0,0"/>
              </StackPanel>
              <CheckBox x:Name="BootEx" Content="Use 2023-signed boot manager (only if the Surface has the Secure Boot 2023 CA / revocation updates applied)"/>
              <Button x:Name="ServiceCenter" Content="Service center" Margin="0,3" ToolTip="Deployment profiles, offline tools and history"/>
              <Button x:Name="CreateVhd" Content="Create test VHDX" ToolTip="Attach a new expandable 64 GB virtual disk in your work folder."/><CheckBox x:Name="ShowVirtual" Content="List virtual disks (VHD/VHDX) - for testing"/>
            </StackPanel>
          </Expander>
          <Border Background="{DynamicResource AlertBrush}" BorderBrush="{DynamicResource AlertEdgeBrush}" BorderThickness="1" CornerRadius="6" Padding="10,8" Margin="0,8,0,0">
            <DockPanel>
              <TextBox x:Name="Confirm" DockPanel.Dock="Right" Width="110" FontWeight="SemiBold" AutomationProperties.Name="Type ERASE to confirm erasing the selected disk"/>
              <TextBlock DockPanel.Dock="Right" Text="Type ERASE to confirm:" VerticalAlignment="Center" Margin="12,0,8,0"/>
              <TextBlock x:Name="ConfirmTarget" Foreground="{DynamicResource DangerBrush}" TextWrapping="Wrap" VerticalAlignment="Center"
                         Text="Select a target SSD. Everything on it will be erased."/>
            </DockPanel>
          </Border>
        </StackPanel>
      </Border>

      <!-- Live PowerShell console -->
      <Expander Grid.Row="3" x:Name="Console" Header="Technical console" Margin="0,3" IsExpanded="False" FontWeight="SemiBold">
      <Border Height="200" Margin="0,6,0,0" Background="#012456" BorderBrush="#0B2E6B" BorderThickness="1" CornerRadius="8">
        <DockPanel>
          <Border DockPanel.Dock="Top" Background="#0B1F44" CornerRadius="7,7,0,0" Padding="12,5">
            <DockPanel>
              <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
                <CheckBox x:Name="AutoScroll" Content="Auto-scroll" IsChecked="True" Foreground="#CBD5E1" Margin="0,0,10,0"/>
                <Button x:Name="ClearLog" Content="Clear" MinWidth="0" Padding="8,1"/>
                <Button x:Name="CopyLog" Content="Copy" MinWidth="0" Padding="8,1"/>
              </StackPanel>
              <TextBlock Text="PowerShell - live activity" Foreground="#E5E7EB" FontWeight="SemiBold" VerticalAlignment="Center"/>
            </DockPanel>
          </Border>
          <RichTextBox x:Name="Log" IsReadOnly="True" Background="#012456" Foreground="#EEEDF0" BorderThickness="0"
                       FontFamily="Cascadia Mono, Consolas" FontSize="12" Padding="6,4"
                       VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
            <FlowDocument PagePadding="0"/>
          </RichTextBox>
        </DockPanel>
      </Border>
      </Expander>
    </Grid>
    </ScrollViewer>
  </DockPanel>
</Window>
'@

[xml]$finderXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Find recovery image" Width="900" Height="820" MinWidth="760" MinHeight="640"
        WindowStartupLocation="CenterOwner" Background="{DynamicResource CanvasBrush}" Foreground="{DynamicResource InkBrush}" FontFamily="Segoe UI" FontSize="13" ShowInTaskbar="False">
  <Window.Resources>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{DynamicResource InkBrush}"/>
      <Setter Property="Margin" Value="0,4,22,4"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>
    <Style TargetType="Expander"><Setter Property="Foreground" Value="{DynamicResource InkBrush}"/></Style>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="12,5"/>
      <Setter Property="MinWidth" Value="80"/>
      <Setter Property="Margin" Value="6,0,0,0"/>
    </Style>
  </Window.Resources>
  <DockPanel Margin="16">
    <Border DockPanel.Dock="Top" Background="{DynamicResource CardBrush}" BorderBrush="{DynamicResource EdgeBrush}" BorderThickness="1" CornerRadius="8" Padding="14,12" Margin="0,0,0,10">
      <StackPanel>
        <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
            <Button x:Name="MsShow" Content="Show Microsoft window" IsEnabled="False"/>
            <Button x:Name="MsForget" Content="Forget sign-in"/>
          </StackPanel>
          <TextBlock Text="Search Microsoft servers" FontSize="15" FontWeight="SemiBold" VerticalAlignment="Center"/>
        </DockPanel>
        <TextBlock Foreground="{DynamicResource HintBrush}" TextWrapping="Wrap" Margin="0,4,0,10"
                   Text="Microsoft only releases recovery images to a signed-in Microsoft account for a valid serial number. Sign in on Microsoft's own page in the window that opens - OrclSSDFlash never sees your password. The sign-in is remembered for the next SSD."/>
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="100"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <TextBlock Text="Account" VerticalAlignment="Center"/>
          <StackPanel Grid.Column="1" Grid.ColumnSpan="2" Orientation="Horizontal">
            <Button x:Name="MsConnect" Content="Sign in to Microsoft" FontWeight="SemiBold" Margin="0"/>
            <Ellipse x:Name="MsDot" Width="10" Height="10" Fill="#9CA3AF" Margin="14,0,6,0" VerticalAlignment="Center"/>
            <TextBlock x:Name="MsStatus" Text="Not connected" VerticalAlignment="Center"/>
          </StackPanel>

          <TextBlock Grid.Row="1" Text="Product" VerticalAlignment="Center" Margin="0,8,0,0"/>
          <ComboBox x:Name="MsProduct" Grid.Row="1" Grid.Column="1" Margin="0,8,0,0" DisplayMemberPath="text" IsEnabled="False"/>

          <TextBlock Grid.Row="2" Text="Serial number" VerticalAlignment="Center" Margin="0,8,0,0"/>
          <StackPanel Grid.Row="2" Grid.Column="1" Orientation="Horizontal" Margin="0,8,0,0">
            <TextBox x:Name="Serial" Width="190" CharacterCasing="Upper" FontFamily="Consolas" FontSize="14" Padding="4,3" MaxLength="20"/>
            <Button x:Name="MsSearch" Content="Search" FontWeight="SemiBold" IsEnabled="False" Margin="8,0,0,0"/>
            <TextBlock x:Name="SerialHelp" Text="Where is the serial?" Foreground="#2563EB" TextDecorations="Underline" Cursor="Hand"
                       VerticalAlignment="Center" Margin="14,0,0,0"/>
          </StackPanel>
        </Grid>
        <TextBlock x:Name="MsMessage" TextWrapping="Wrap" Margin="100,8,0,0" Foreground="{DynamicResource DangerBrush}" Visibility="Collapsed"/>
        <ListView x:Name="MsResults" Height="96" Margin="100,8,0,0" SelectionMode="Single">
          <ListView.View>
            <GridView>
              <GridViewColumn Header="Download" Width="300" DisplayMemberBinding="{Binding text}"/>
              <GridViewColumn Header="Details" Width="340" DisplayMemberBinding="{Binding context}"/>
            </GridView>
          </ListView.View>
        </ListView>
        <DockPanel Margin="0,6,0,0">
          <Button x:Name="OfficialPage" DockPanel.Dock="Right" Content="Open Microsoft in browser"/>
          <TextBlock Text="SHA-256 (optional)" VerticalAlignment="Center" Margin="0,0,8,0"/>
          <TextBox x:Name="ExpectedHash" AutomationProperties.Name="Optional trusted SHA-256 checksum" ToolTip="Paste a trusted SHA-256 checksum for this ZIP."/>
        </DockPanel>
        <DockPanel Margin="0,8,0,0">
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
            <Button x:Name="MsDownload" Content="Download selected" FontWeight="SemiBold" IsEnabled="False"/>
            <Button x:Name="PauseDownload" Content="Pause" Visibility="Collapsed"/><Button x:Name="MsCancelDownload" Content="Cancel download" Visibility="Collapsed"/>
          </StackPanel>
          <StackPanel VerticalAlignment="Center">
            <TextBlock x:Name="MsProgressText" Foreground="{DynamicResource HintBrush}" TextTrimming="CharacterEllipsis"/>
            <ProgressBar x:Name="MsProgress" Height="6" Margin="0,3,0,0" Maximum="100" Visibility="Collapsed"/>
          </StackPanel>
        </DockPanel>
      </StackPanel>
    </Border>
    <DockPanel DockPanel.Dock="Bottom" Margin="0,10,0,0">
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
        <Button x:Name="UseSelected" Content="Use selected image" FontWeight="SemiBold" IsEnabled="False"/>
        <Button x:Name="CloseFinder" Content="Close" IsCancel="True"/>
      </StackPanel>
      <StackPanel Orientation="Horizontal">
        <Button x:Name="Rescan" Content="Rescan" Margin="0"/>
        <Button x:Name="AddFolder" Content="Search a folder..."/>
      </StackPanel>
    </DockPanel>
    <Border Background="{DynamicResource CardBrush}" BorderBrush="{DynamicResource EdgeBrush}" BorderThickness="1" CornerRadius="8" Padding="14,12">
      <DockPanel>
        <DockPanel DockPanel.Dock="Top" Margin="0,0,0,8">
          <TextBlock x:Name="ScanStatus" DockPanel.Dock="Right" Foreground="{DynamicResource HintBrush}" VerticalAlignment="Center"/>
          <TextBlock Text="Recovery images on this PC" FontSize="15" FontWeight="SemiBold"/>
        </DockPanel>
        <ProgressBar x:Name="ScanProgress" DockPanel.Dock="Top" Height="3" IsIndeterminate="True" Margin="0,0,0,6" Visibility="Collapsed"/>
        <DockPanel DockPanel.Dock="Top" Margin="0,0,0,6">
          <CheckBox x:Name="CompareHashes" DockPanel.Dock="Right" Content="Check duplicates on scan" ToolTip="Read matching files in full. May be slow on network drives."/>
          <TextBlock Text="Filter" VerticalAlignment="Center" Margin="0,0,6,0"/>
          <TextBox x:Name="LibraryFilter" AutomationProperties.Name="Filter recovery images" ToolTip="Model, architecture, build, language or file name"/>
        </DockPanel>
        <ListView x:Name="Results" SelectionMode="Single">
          <ListView.ItemContainerStyle>
            <Style TargetType="ListViewItem">
              <Setter Property="Padding" Value="2,3"/>
              <Setter Property="ToolTip" Value="{Binding Path}"/>
              <Style.Triggers>
                <DataTrigger Binding="{Binding Usable}" Value="False">
                  <Setter Property="Foreground" Value="#9CA3AF"/>
                </DataTrigger>
              </Style.Triggers>
            </Style>
          </ListView.ItemContainerStyle>
          <ListView.View>
            <GridView>
              <GridViewColumn Header="Duplicate of" Width="100" DisplayMemberBinding="{Binding DuplicateOf}"/><GridViewColumn Header="Language" Width="78" DisplayMemberBinding="{Binding Language}"/><GridViewColumn Header="Match" Width="95" DisplayMemberBinding="{Binding MatchText}"/>
              <GridViewColumn Header="Name" Width="250" DisplayMemberBinding="{Binding Name}"/>
              <GridViewColumn Header="Model" Width="120" DisplayMemberBinding="{Binding Model}"/>
              <GridViewColumn Header="Arch" Width="55" DisplayMemberBinding="{Binding Architecture}"/>
              <GridViewColumn Header="Build" Width="55" DisplayMemberBinding="{Binding Build}"/>
              <GridViewColumn Header="Size" Width="65" DisplayMemberBinding="{Binding SizeText}"/>
              <GridViewColumn Header="Details" Width="230" DisplayMemberBinding="{Binding Note}"/>
            </GridView>
          </ListView.View>
        </ListView>
      </DockPanel>
    </Border>
  </DockPanel>
</Window>
'@

# Translations apply to UI labels only. Paths, device names, log output and commands stay literal.
$script:Language = 'EN'
$script:Bg = @{}
$dictionary = if (Get-Variable -Name OrclBulgarian -ValueOnly -ErrorAction SilentlyContinue) {
    $OrclBulgarian
} else {
    [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Languages/bg-BG.json'), [Text.Encoding]::UTF8)
}
foreach ($entry in ($dictionary | ConvertFrom-Json).PSObject.Properties) {
    $script:Bg[$entry.Name] = $entry.Value
}
function Get-UiText {
    param([string]$Text)
    if ($script:Language -eq 'BG' -and $script:Bg.ContainsKey($Text)) { return $script:Bg[$Text] }
    $Text
}
function Get-TranslatedControls {
    param($View)
    if ($View -isnot [Windows.DependencyObject]) { return }
    $properties = @()
    if (-not [Windows.Data.BindingOperations]::IsDataBound($View,[Windows.FrameworkElement]::ToolTipProperty)) { $properties += 'ToolTip' }
    if ($View -is [Windows.Controls.TextBlock]) { $properties += 'Text' }
    if ($View -is [Windows.Controls.Primitives.ButtonBase]) { $properties += 'Content' }
    if ($View -is [Windows.Controls.Expander]) { $properties += 'Header' }
    if ($View -is [Windows.Window]) { $properties += 'Title' }
    if ($View -is [Windows.Controls.ListView] -and $View.View) {
        foreach ($column in $View.View.Columns) {
            if ($column.Header -is [string] -and $script:Bg.ContainsKey($column.Header)) {
                [pscustomobject]@{Control=$column; Property='Header'; Original=$column.Header}
            }
        }
    }
    foreach ($property in $properties) {
        $label = $View.$property
        if ($label -is [string] -and $script:Bg.ContainsKey($label)) {
            [pscustomobject]@{Control=$View; Property=$property; Original=$label}
        }
    }
    if ($View -is [Windows.Controls.ItemsControl] -or $View -is [Windows.Controls.Primitives.TextBoxBase]) { return }
    foreach ($child in [Windows.LogicalTreeHelper]::GetChildren($View)) {
        Get-TranslatedControls $child
    }
}
function Set-TranslatedControls {
    param($Labels)
    foreach ($label in $Labels) {
        $property = $label.Property
        $current = $label.Control.$property
        if ($current -eq $label.Original -or $current -eq $script:Bg[$label.Original]) {
            $label.Control.$property = Get-UiText $label.Original
        }
    }
}
function Update-Language {
    $script:Language = if ($ui.UiLanguage.SelectedIndex -eq 1) { 'BG' } else { 'EN' }
    Set-TranslatedControls $script:Labels
    foreach ($themeItem in $ui.Theme.Items) {
        $themeItem.Content = Get-UiText $themeItem.Tag
    }
    $ui.Confirm.Text = ''
    Show-ImageInfo
    New-LayoutLegend
    Update-DiskRows
    Update-Ui
}


$window = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($node in $xaml.SelectNodes('//*[@*[local-name()="Name"]]')) {
    $name = $node.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml')
    if ($name) { $ui[$name] = $window.FindName($name) }
}
$window.Dispatcher.Add_UnhandledException({
        param($s, $e)
        $e.Handled = $true
        Write-UiLogFile "UNHANDLED: $($e.Exception)"
        try { Add-Log "Internal error: $($e.Exception.Message)" 'error' } catch { }
    })
$ui.AppTitle.Text = "OrclSSDFlash $AppVersion"


$script:Queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
$script:Sync = [hashtable]::Synchronized(@{ Cancel = $false })
$script:Worker = $null
$script:Busy = $false
$script:Mode = $null
$script:Prepared = $null
$script:PreparedFor = $null
$script:PreparingFor = $null
$script:SessionImages = [Collections.Generic.List[object]]::new()
$script:PendingImage = $null
$script:StartedAt = $null
$script:CloseWhenDone = $false
$script:LogFile = if ($RenderPreview) { $null } else { New-OrclLogFilePath }
$script:DiskRefreshPending = $false
Set-OrclHost -LogFile $script:LogFile

#region Helpers

function New-Brush {
    param([string]$Hex)
    if ($script:Dark -and $script:DarkColors.ContainsKey($Hex)) { $Hex = $script:DarkColors[$Hex] }
    $b = (New-Object Windows.Media.BrushConverter).ConvertFromString($Hex)
    $b.Freeze()
    $b
}

$script:ConsoleBrush = @{
    time = New-Brush '#7F8FA6'; log = New-Brush '#EEEDF0'; cmd = New-Brush '#F9F1A5'; status = New-Brush '#61D6D6'
    warn = New-Brush '#F9C74F'; error = New-Brush '#FF8A80'; progress = New-Brush '#9CDCFE'
}
$script:ProgressRun = $null
$script:ProgressLabel = $null

# Appends one colored line to the console pane and returns the text Run.
function Add-ConsoleLine {
    param([string]$Text, [string]$Kind = 'log')
    $prefix = switch ($Kind) { 'cmd' { 'PS> ' } 'status' { '==> ' } 'warn' { 'WARNING: ' } 'error' { 'ERROR: ' } default { '' } }
    $brush = $script:ConsoleBrush[$Kind]
    if (-not $brush) { $brush = $script:ConsoleBrush.log }
    $para = New-Object Windows.Documents.Paragraph
    $para.Margin = New-Object Windows.Thickness 0
    $time = New-Object Windows.Documents.Run ('{0:HH:mm:ss} ' -f (Get-Date))
    $time.Foreground = $script:ConsoleBrush.time
    $run = New-Object Windows.Documents.Run ($prefix + $Text)
    $run.Foreground = $brush
    if ($Kind -in 'cmd', 'status', 'error') { $run.FontWeight = 'SemiBold' }
    $para.Inlines.Add($time)
    $para.Inlines.Add($run)
    $blocks = $ui.Log.Document.Blocks
    $blocks.Add($para)
    while ($blocks.Count -gt 4000) { [void]$blocks.Remove($blocks.FirstBlock) }
    if ($ui.AutoScroll.IsChecked) { $ui.Log.ScrollToEnd() }
    $script:ProgressRun = $null
    $run
}

function Add-Log {
    param([string]$Text, [string]$Kind = 'log')
    [void](Add-ConsoleLine $Text $Kind)
}

# Draws a DISM-style progress bar that redraws in place while the same task runs.
function Set-ConsoleProgress {
    param([string]$Label, [double]$Percent)
    $filled = [int][math]::Floor([math]::Max(0, [math]::Min(100, $Percent)) / 2.5)
    $bar = '[{0}{1}] {2,5:N1}%  {3}' -f ('=' * $filled), (' ' * (40 - $filled)), $Percent, $Label
    if ($script:ProgressRun -and $script:ProgressLabel -eq $Label) {
        $script:ProgressRun.Text = $bar
        if ($ui.AutoScroll.IsChecked) { $ui.Log.ScrollToEnd() }
        return
    }
    $run = Add-ConsoleLine $bar 'progress'
    $script:ProgressRun = $run
    $script:ProgressLabel = $Label
}

function Get-ConsoleText {
    (New-Object Windows.Documents.TextRange $ui.Log.Document.ContentStart, $ui.Log.Document.ContentEnd).Text
}

function Write-UiLogFile {
    param([string]$Text)
    try { [IO.File]::AppendAllText($script:LogFile, ('[{0:HH:mm:ss}] UI     {1}' -f (Get-Date), $Text) + [Environment]::NewLine) } catch { }
}

function Show-Message {
    param([string]$Text, [string]$Icon = 'Information', [string]$Buttons = 'OK')
    $default = if ($Buttons -eq 'YesNo') { 'No' } else { 'OK' }
    [Windows.MessageBox]::Show($window, (Get-UiText $Text), 'OrclSSDFlash', $Buttons, $Icon, $default)
}

function Get-RecoverySize {
    $v = 0
    if ([int]::TryParse($ui.RecoverySize.Text.Trim(), [ref]$v) -and $v -ge 600 -and $v -le 16384) { return $v }
    $null
}

function Get-ProtectedPaths {
    @($ui.ImagePath.Text.Trim(), $ui.WorkDir.Text.Trim(), $env:TEMP) | Where-Object { $_ }
}

function Update-WorkFree {
    $ui.WorkFree.Text = ''
    if ($RenderPreview) { return }
    try {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($ui.WorkDir.Text.Trim()))
        $free = (New-Object IO.DriveInfo $root).AvailableFreeSpace
        $ui.WorkFree.Text = '{0:N0} GB free' -f ($free / 1GB)
        $ui.WorkFree.Foreground = if ($free -lt 20GB) { New-Brush '#DC2626' } else { New-Brush '#6B7280' }
    }
    catch { }
}

function Update-Ui {
    $busy = $script:Busy
    foreach ($c in 'ImagePath', 'FindImage', 'GetImage', 'BrowseFile', 'BrowseFolder', 'WorkDir', 'BrowseWork', 'Refresh', 'DiskRows',
        'TakeOffline', 'Verify', 'CleanupOnExit', 'RecoverySize', 'BootEx', 'ShowVirtual', 'Confirm') {
        $ui[$c].IsEnabled = -not $busy
    }
    $ui.Editions.IsEnabled = (-not $busy) -and $script:Prepared -and $ui.Editions.Items.Count -gt 1
    $ui.Prepare.IsEnabled = (-not $busy) -and -not $script:MsDownloading -and [bool]$ui.ImagePath.Text.Trim()
    $ui.Cancel.IsEnabled = $busy -and -not $script:Sync.Cancel

    $disk = $script:SelectedDisk
    $ui.Diagnostics.IsEnabled = -not $busy -and $disk -and $disk.Eligible
    $ui.CreateVhd.IsEnabled = -not $busy -and $ui.Expert.IsChecked -and [bool]$ui.WorkDir.Text.Trim()
    $canPlan = -not $busy -and -not $script:MsDownloading -and $disk -and $disk.Eligible -and $script:Prepared -and $ui.Editions.SelectedItem -and (Test-ArchMatch) -and
        [bool]$ui.WorkDir.Text.Trim() -and ($null -ne (Get-RecoverySize))
    $ui.ServiceCenter.IsEnabled = -not $busy -and -not $script:MsDownloading
    $ui.DryRun.IsEnabled = $canPlan
    $ui.Confirm.IsEnabled = $canPlan
    if ($disk -and $disk.Eligible) {
        $ui.ConfirmTarget.Text = (Get-UiText 'Disk {0} - {1} ({2}, {3}) will be completely erased.') -f $disk.Number, $disk.FriendlyName, $disk.SizeText, $disk.BusType
        if ($disk.DataWarning) { $ui.ConfirmTarget.Text += " $(Get-UiText $disk.DataWarning)" }
    }
    elseif ($disk) { $ui.ConfirmTarget.Text = "Disk $($disk.Number) cannot be used: $($disk.Status)." }
    else { $ui.ConfirmTarget.Text = (Get-UiText 'Select a target SSD. Everything on it will be erased.') }

    $ui.Help.IsEnabled = -not $busy
    $ui.UiLanguage.IsEnabled = -not $busy
    $ui.Theme.IsEnabled = -not $busy
    $ui.Expert.IsEnabled = -not $busy
    $ui.DeviceProfile.IsEnabled = -not $busy
    $ui.Flash.IsEnabled = $canPlan -and $ui.Confirm.Text.Trim() -ceq 'ERASE'
}

function Update-Disks {
    if ($script:Busy) { $script:DiskRefreshPending = $true; return }
    $script:DiskRefreshPending = $false
    # Arrival, removal or a failed refresh invalidates the operator's previous consent.
    $script:SelectedDisk = $null
    $ui.Confirm.Text = ''
    Add-Log 'Get-Disk | Sort-Object Number' 'cmd'
    try {
        $disks = @(Get-OrclDiskCandidate -ProtectedPaths (Get-ProtectedPaths) -AllowVirtual:([bool]$ui.ShowVirtual.IsChecked))
    }
    catch {
        Add-Log "Could not list disks: $($_.Exception.Message)" 'error'
        $disks = @()
    }
    foreach ($d in $disks) {
        Add-Log ('  Disk {0,-2} {1,-34} {2,9} {3,-8} {4}' -f $d.Number, $d.FriendlyName, $d.SizeText, $d.BusType, $d.Status)
    }
    $script:DiskList = $disks
    Update-DiskRows
    Update-Ui
}
function Reset-Prepared {
    $script:Prepared = $null
    $script:PreparedFor = $null
    $ui.Editions.ItemsSource = $null
    $ui.ImageInfo.Text = (Get-UiText 'Click Load image to read the image.')
    Update-Ui
}

function Get-RequiredArch {
    $item = $ui.DeviceProfile.SelectedItem
    if ($item) { [string]$item.Tag } else { '' }
}

# $true when the selected edition matches the chosen device's CPU architecture.
function Test-ArchMatch {
    $img = $ui.Editions.SelectedItem
    $need = Get-RequiredArch
    if (-not $img -or -not $need) { return $true }
    Test-OrclArchitecture $need $img.Architecture
}

function Show-ImageInfo {
    $img = $ui.Editions.SelectedItem
    if (-not $img) { return }
    $arch = switch ($img.Architecture) { 'arm64' { 'ARM64' } 'x64' { 'x64 (Intel/AMD)' } default { $img.Architecture } }
    $lang = if ($img.Languages) { ($img.Languages -join ', ') } else { '' }
    if (Test-ArchMatch) {
        $ui.ImageInfo.Text = '{0} - {1:N1} GB - {2}' -f $arch, ($img.SizeBytes / 1GB), $lang
        $ui.ImageInfo.Foreground = New-Brush '#6B7280'
    }
    else {
        $ui.ImageInfo.Text = "This is an $arch image. $($ui.DeviceProfile.SelectedItem.Content) needs $(Get-RequiredArch). Download the recovery image for that model."
        $ui.ImageInfo.Foreground = New-Brush '#DC2626'
    }
}

function Start-Worker {
    param([string]$Mode, [hashtable]$Params)
    if ($script:Busy -or $script:Worker) { return }
    $script:Sync.Cancel = $false
    $script:Busy = $true
    $script:Mode = $Mode
    $script:StartedAt = Get-Date
    $ui.Progress.IsIndeterminate = $false
    $ui.Progress.Value = 0
    Update-Ui

    $rs = $null
    $ps = $null
    try {
        $rs = [runspacefactory]::CreateRunspace()
        $rs.ApartmentState = 'MTA'
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript({
                param($ModuleText, $Queue, $Sync, $LogFile, $Mode, $Params)
                $result = $null
                $failed = $null
                try {
                    New-Module -Name FlashEngine -ScriptBlock ([scriptblock]::Create($ModuleText)) | Import-Module -Force
                    Set-OrclHost -Sink $Queue -Control $Sync -LogFile $LogFile
                    switch ($Mode) {
                        'prepare' { $result = Initialize-OrclImageSource @Params }
                        'update' { $result = Save-OrclUpdate @Params }
                        'service' { $result = Invoke-OrclService @Params }
                        'diagnostics' { $result = Get-OrclDiskDiagnostics @Params }
                        'vhd' { $result = New-OrclTestDisk @Params }
                        'dry' { $result = Invoke-OrclFlash @Params -DryRun }
                        'flash' { $result = Invoke-OrclFlash @Params }
                    }
                }
                catch {
                    $failed = $_.Exception.Message
                    if ($_.Exception -is [OperationCanceledException]) { $failed = 'Cancelled.' }
                    try { Write-OrclEvent error $failed } catch { $Queue.Enqueue([pscustomobject]@{ Kind = 'error'; Message = $failed; Percent = -1; Data = $null }) }
                }
                finally {
                    $Queue.Enqueue([pscustomobject]@{ Kind = 'done'; Message = $Mode; Percent = -1; Data = [pscustomobject]@{ Result = $result; Error = $failed } })
                }
            })
        foreach ($a in @($ModuleText, $script:Queue, $script:Sync, $script:LogFile, $Mode, $Params)) { [void]$ps.AddArgument($a) }
        $script:Worker = @{ PS = $ps; Runspace = $rs; Handle = $ps.BeginInvoke() }
    }
    catch {
        if ($ps) { $ps.Dispose() }
        if ($rs) { $rs.Dispose() }
        $script:Busy = $false
        $ui.Confirm.Clear()
        Update-Ui
        Add-Log $_.Exception.Message 'error'
        Show-Message $_.Exception.Message 'Error' | Out-Null
    }
}

function Complete-Worker {
    param($Evt)
    if ($script:Worker) {
        try { $script:Worker.PS.EndInvoke($script:Worker.Handle) | Out-Null }
        catch { $Evt.Data.Error = $_.Exception.Message }
        $script:Worker.PS.Dispose()
        $script:Worker.Runspace.Dispose()
        $script:Worker = $null
    }
    $script:Busy = $false
    $outcome = $Evt.Data
    $mode = $Evt.Message
    if ($null -eq $outcome.Result -and -not $outcome.Error) {
        $outcome.Error = 'No result received. Check the log before continuing.'
    }

    if ($mode -eq 'prepare') {
        if (-not $outcome.Error -and $outcome.Result) {
            $script:Prepared = $outcome.Result
            if ($script:Prepared.Extracted) { $script:SessionImages.Add($script:Prepared) }
            $script:PreparedFor = $script:PreparingFor
            $ui.Editions.ItemsSource = @($script:Prepared.Images)
            $ui.Editions.SelectedIndex = 0
            Show-ImageInfo
            $ui.Status.Text = (Get-UiText 'Image loaded. Select the target SSD.')
            $ui.Progress.Value = 100
            Update-Disks
        }
        else {
            $ui.Status.Text = (Get-UiText 'Could not load the image.')
            $ui.Progress.Value = 0
            if ($outcome.Error -ne 'Cancelled.') { Show-Message "Could not load the image:`n`n$($outcome.Error)" 'Error' | Out-Null }
        }
    }
    elseif ($mode -eq 'update') {
        $ui.Status.Text = if ($outcome.Error) { Get-UiText 'Update download failed.' } else { Get-UiText 'Update file verified.' }
        if ($outcome.Error) { Show-Message $outcome.Error 'Warning' | Out-Null }
        else { Show-Message ([string]$outcome.Result) | Out-Null }
    }
    elseif ($mode -eq 'service') {
        $ui.Status.Text = if ($outcome.Error) { Get-UiText 'Service operation stopped.' } else { Get-UiText 'Service operation complete.' }
        if ($outcome.Error) { Show-Message $outcome.Error 'Warning' | Out-Null }
        else { Show-Message ([string]$outcome.Result) | Out-Null }
        Update-Disks
    }
    elseif ($mode -eq 'diagnostics') {
        if ($outcome.Error -or -not $outcome.Result) {
            $ui.Status.Text = if ($outcome.Error -eq 'Cancelled.') { Get-UiText 'Health check cancelled.' } else { Get-UiText 'Health check failed.' }
            if ($outcome.Error -ne 'Cancelled.') {
                Show-Message "Health check failed.`n`n$($outcome.Error)" 'Warning' | Out-Null
            }
        }
        else {
            $report = $outcome.Result
            $text = $report.Text
            $icon = 'Information'
            if ($report.Warnings.Count) {
                $icon = 'Warning'
                $text = ($report.Warnings -join "`n") + "`n`n" + $text
            }
            $ui.Status.Text = (Get-UiText 'Health check finished.')
            Show-Message $text $icon | Out-Null
        }
        Update-Disks
    }
    elseif ($mode -in 'dry','vhd') {
        $ui.Confirm.Text = ''
        if ($outcome.Error) {
            $ui.Status.Text = (Get-UiText 'Check failed.')
            Show-Message $outcome.Error 'Warning' | Out-Null
        }
        elseif ($mode -eq 'dry') {
            $ui.Status.Text = (Get-UiText 'Dry run passed. No changes made to the disk.')
            Show-Message "Dry run - planned commands only`n`n$($outcome.Result)" | Out-Null
        }
        else {
            $ui.ShowVirtual.IsChecked = $true
            Update-Disks
            $ui.Status.Text = (Get-UiText 'Test VHDX attached.')
            Show-Message "Test disk attached: $($outcome.Result)`nSelect the new virtual disk manually. Detach it in Disk Management after testing." | Out-Null
        }
    }
    elseif ($mode -eq 'flash') {
        $ui.Confirm.Text = ''
        if (-not $outcome.Error -and $outcome.Result) {
            $r = $outcome.Result
            $ui.Status.Text = ((Get-UiText 'Disk {0}') -f $r.DiskNumber) + ' - ' + (Get-UiText $r.Status)
            $icon = switch ($r.Status) { 'Success' { 'Information' } 'Partial' { 'Warning' } default { 'Error' } }
            $details = foreach ($check in $r.Checks) {
                if (-not $check.Passed) { "$($check.Name): $($check.Detail)" }
            }
            $notice = if ($r.TakenOffline) { Get-UiText 'Disk offline. Use Safely Remove Hardware for USB.' } else { Get-UiText 'Keep the disk connected until Windows confirms safe removal or shut down the PC.' }
            $reportNote = if ($r.ReportPath) { "Report: $($r.ReportPath)" } else { Get-UiText 'HTML report not saved. Check the log.' }
            $summary = (@($ui.Status.Text, ($details -join "`n"), $notice, $reportNote) | Where-Object { $_ }) -join "`n`n"
            if ($r.Status -eq 'Failed') { $ui.Progress.Value = 0 }
            Show-Message $summary $icon | Out-Null
        }
        else {
            $ui.Progress.Value = 0
            $ui.Status.Text = if ($outcome.Error -eq 'Cancelled.') { Get-UiText 'Cancelled. Check the log for incomplete steps.' } else { Get-UiText 'Flash failed. See the log.' }
            if ($outcome.Error -ne 'Cancelled.') {
                Show-Message "Flashing failed:`n`n$($outcome.Error)`n`nCheck the log before using the disk. If partitioning started, the installation may be incomplete." 'Error' | Out-Null
            }
        }
        Update-Disks
    }
    $ui.Elapsed.Text = ''
    Update-Ui
    if ($script:DiskRefreshPending) {
        $script:DiskRefreshPending = $false
        Update-Disks
    }
    if ($script:CloseWhenDone) {
        $script:CloseWhenDone = $false
        $window.Close()
        return
    }
    if ($script:PendingImage) {
        $ui.ImagePath.Text = $script:PendingImage
        $script:PendingImage = $null
        if ($mode -eq 'flash') { Start-Prepare -NoPrompt }
    }
}

function Invoke-QueuePump {
    $evt = $null
    $count = 0
    while ($count -lt 200 -and $script:Queue.TryDequeue([ref]$evt)) {
        $count++
        try {
        switch ($evt.Kind) {
            'progress' {
                if ($evt.Percent -ge 0) { $ui.Progress.Value = [math]::Min(100, $evt.Percent) }
                $ui.Status.Text = '{0}  {1:N0}%' -f $evt.Message, [math]::Max(0, $evt.Percent)
                if ($evt.Percent -gt 0) { Set-ConsoleProgress $evt.Message $evt.Percent }
            }
            'status' { $ui.Status.Text = $evt.Message; Add-Log $evt.Message 'status' }
            'done' { Complete-Worker $evt }
            'data' { Invoke-DataEvent $evt }
            default { Add-Log $evt.Message $evt.Kind }
        }
        }
        catch {
            Write-UiLogFile "Event $($evt.Kind)/$($evt.Message) failed: $($_.Exception)"
            try { Add-Log "Internal error handling $($evt.Kind) event: $($_.Exception.Message)" 'error' } catch { }
        }
    }
    # A worker can terminate before its script starts, without queuing a done event.
    if ($script:Worker -and $script:Worker.Handle.IsCompleted -and $script:Queue.IsEmpty) {
        $failure = [pscustomobject]@{ Result=$null; Error='The background operation ended unexpectedly.' }
        Complete-Worker ([pscustomobject]@{ Message=$script:Mode; Data=$failure })
    }
    if ($script:Busy -and $script:StartedAt) {
        $ui.Elapsed.Text = '{0:hh\:mm\:ss}' -f ((Get-Date) - $script:StartedAt)
    }
}

#region Disk layout preview

$script:RoleStyle = [ordered]@{
    efi      = @('#0EA5E9', 'EFI System')
    msr      = @('#9CA3AF', 'Reserved (MSR)')
    windows  = @('#2563EB', 'Windows')
    recovery = @('#8B5CF6', 'Recovery')
    data     = @('#14B8A6', 'Data')
    other    = @('#F59E0B', 'Other')
    free     = @('#111827', 'Unallocated')
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1TB) { '{0:N2} TB' -f ($Bytes / 1TB) }
    elseif ($Bytes -ge 1GB) { '{0:N1} GB' -f ($Bytes / 1GB) }
    else { '{0:N0} MB' -f ($Bytes / 1MB) }
}

function New-TextLine {
    param([string]$Text, [double]$Size = 11.5, [string]$Weight = 'Normal', [string]$Color = '#111827')
    $tb = New-Object Windows.Controls.TextBlock
    $tb.Text = Get-UiText $Text
    $tb.FontSize = $Size
    $tb.FontWeight = $Weight
    $tb.Foreground = New-Brush $Color
    $tb.ToolTip = $tb.Text
    $tb.TextTrimming = 'CharacterEllipsis'
    $tb
}

function New-LayoutLegend {
    $ui.LayoutLegend.Children.Clear()
    foreach ($k in 'efi', 'msr', 'windows', 'recovery', 'data', 'free') {
        $sp = New-Object Windows.Controls.StackPanel
        $sp.Orientation = 'Horizontal'
        $sp.Margin = New-Object Windows.Thickness 10, 0, 0, 0
        $sq = New-Object Windows.Shapes.Rectangle
        $sq.Width = 10; $sq.Height = 10; $sq.Fill = New-Brush $script:RoleStyle[$k][0]
        $sq.Margin = New-Object Windows.Thickness 0, 0, 4, 0
        $sq.VerticalAlignment = 'Center'
        [void]$sp.Children.Add($sq)
        [void]$sp.Children.Add((New-TextLine $script:RoleStyle[$k][1] 11 'Normal' '#4B5563'))
        [void]$ui.LayoutLegend.Children.Add($sp)
    }
}

# One Disk Management style row: a disk header block followed by partitions drawn to scale
# (small partitions get a minimum width so they stay readable).
function New-LayoutRow {
    param([string[]]$Header, [object[]]$Parts, [long]$DiskSize, [string]$Caption)
    $row = New-Object Windows.Controls.Grid
    $row.Height = 68
    $row.Margin = New-Object Windows.Thickness 0, 0, 0, 8
    $c0 = New-Object Windows.Controls.ColumnDefinition; $c0.Width = New-Object Windows.GridLength 172
    $c1 = New-Object Windows.Controls.ColumnDefinition; $c1.Width = New-Object Windows.GridLength 1, ([Windows.GridUnitType]::Star)
    $row.ColumnDefinitions.Add($c0); $row.ColumnDefinitions.Add($c1)

    $head = New-Object Windows.Controls.Border
    $head.Background = New-Brush '#F3F4F6'
    $head.BorderBrush = New-Brush '#9CA3AF'
    $head.BorderThickness = New-Object Windows.Thickness 1
    $head.Padding = New-Object Windows.Thickness 7, 4, 4, 4
    $hs = New-Object Windows.Controls.StackPanel
    for ($i = 0; $i -lt $Header.Count; $i++) {
        $w = if ($i -eq 0) { 'SemiBold' } else { 'Normal' }
        $col = if ($i -eq 1) { '#2563EB' } else { '#111827' }
        [void]$hs.Children.Add((New-TextLine $Header[$i] 11.5 $w $col))
    }
    $head.Child = $hs
    [void]$row.Children.Add($head)

    $bar = New-Object Windows.Controls.Grid
    [Windows.Controls.Grid]::SetColumn($bar, 1)
    $parts = @($Parts | Where-Object { $_ })
    $total = [math]::Max([double]1, [double]$DiskSize)
    $minShare = 0.095
    $col = 0
    foreach ($p in $parts) {
        $share = [math]::Max($minShare, $p.Size / $total)
        $cd = New-Object Windows.Controls.ColumnDefinition
        $cd.Width = New-Object Windows.GridLength ($share * 1000), ([Windows.GridUnitType]::Star)
        if ($parts.Count -le 5) { $cd.MinWidth = 108 }
        $bar.ColumnDefinitions.Add($cd)

        $style = $script:RoleStyle[$p.Role]
        if (-not $style) { $style = $script:RoleStyle.other }
        $cell = New-Object Windows.Controls.Border
        $cell.BorderBrush = New-Brush '#9CA3AF'
        $cell.BorderThickness = New-Object Windows.Thickness 0, 1, 1, 1
        $cell.Background = if ($p.Role -eq 'free') { New-Brush '#F3F4F6' } else { New-Brush '#FFFFFF' }
        [Windows.Controls.Grid]::SetColumn($cell, $col)
        $dock = New-Object Windows.Controls.DockPanel
        $stripe = New-Object Windows.Shapes.Rectangle
        $stripe.Height = 8
        $stripe.Fill = New-Brush $style[0]
        [Windows.Controls.DockPanel]::SetDock($stripe, 'Top')
        [void]$dock.Children.Add($stripe)

        if ($p.UsedBytes -gt 0 -and $p.Size -gt 0) {
            $usage = New-Object Windows.Controls.Grid
            $usage.Height = 4
            $usage.Margin = New-Object Windows.Thickness 5, 0, 5, 4
            $u1 = New-Object Windows.Controls.ColumnDefinition
            $u1.Width = New-Object Windows.GridLength ([math]::Min(1.0, $p.UsedBytes / $p.Size)), ([Windows.GridUnitType]::Star)
            $u2 = New-Object Windows.Controls.ColumnDefinition
            $u2.Width = New-Object Windows.GridLength ([math]::Max(0.0, 1.0 - $p.UsedBytes / $p.Size)), ([Windows.GridUnitType]::Star)
            $usage.ColumnDefinitions.Add($u1); $usage.ColumnDefinitions.Add($u2)
            $usage.Background = New-Brush '#E5E7EB'
            $fill = New-Object Windows.Shapes.Rectangle
            $fill.Fill = New-Brush $style[0]
            [void]$usage.Children.Add($fill)
            [Windows.Controls.DockPanel]::SetDock($usage, 'Bottom')
            [void]$dock.Children.Add($usage)
        }

        $text = New-Object Windows.Controls.StackPanel
        $text.Margin = New-Object Windows.Thickness 5, 2, 4, 0
        $title = $p.Name
        switch ($p.Role) {
            'efi' { $title = 'EFI' }
            'msr' { $title = 'MSR' }
            'recovery' { $title = 'WinRE' }
        }
        if ($p.Letter) { $title = "$title ($($p.Letter))" }
        [void]$text.Children.Add((New-TextLine $title 11 'SemiBold'))
        $line2 = Format-Size $p.Size
        if ($p.FileSystem) { $line2 += " $($p.FileSystem)" }
        [void]$text.Children.Add((New-TextLine $line2 11))
        $line3 = if ($p.Role -eq 'free') { 'Unallocated' }
        elseif ($p.UsedBytes -gt 0) { (Get-UiText '{0} used') -f (Format-Size $p.UsedBytes) }
        elseif ($p.Role -eq 'efi') { Get-UiText 'Boot files' }
        elseif ($p.Role -eq 'msr') { Get-UiText 'Reserved' }
        elseif ($p.Role -eq 'recovery') { Get-UiText 'Recovery tools' }
        else { $p.Notes }
        if ($line3) { [void]$text.Children.Add((New-TextLine $line3 10 'Normal' '#6B7280')) }
        [void]$dock.Children.Add($text)
        $cell.Child = $dock

        $tip = @("$($p.Name)$(if ($p.Number) { "  (partition $($p.Number))" })", "Size: $(Format-Size $p.Size)  ($('{0:N0}' -f $p.Size) bytes)",
            "Offset: $(Format-Size $p.Offset)")
        if ($p.FileSystem) { $tip += "File system: $($p.FileSystem)" }
        if ($p.Label) { $tip += "Label: $($p.Label)" }
        if ($p.Letter) { $tip += "Drive letter: $($p.Letter)" }
        if ($p.GptType) { $tip += "GPT type: {$($p.GptType)}" }
        if ($p.Attributes) { $tip += "Attributes: $($p.Attributes)" }
        if ($p.UsedBytes -gt 0) { $tip += "Used: $(Format-Size $p.UsedBytes)" }
        if ($p.Notes) { $tip += $p.Notes }
        $cell.ToolTip = $tip -join "`n"
        foreach ($line in $text.Children) { $line.ToolTip = $cell.ToolTip }
        [void]$bar.Children.Add($cell)
        $col++
    }
    # Left edge of the first partition.
    $edge = New-Object Windows.Controls.Border
    $edge.IsHitTestVisible = $false
    $edge.BorderBrush = New-Brush '#9CA3AF'
    $edge.BorderThickness = New-Object Windows.Thickness 1, 0, 0, 0
    [Windows.Controls.Grid]::SetColumnSpan($edge, [math]::Max(1, $col))
    [void]$bar.Children.Add($edge)
    [void]$row.Children.Add($bar)

    $wrap = New-Object Windows.Controls.StackPanel
    [void]$wrap.Children.Add((New-TextLine $Caption 11 'SemiBold' '#374151'))
    $row.Margin = New-Object Windows.Thickness 0, 2, 0, 8
    [void]$wrap.Children.Add($row)
    $wrap
}

$script:DiskList = @()
$script:SelectedDisk = $null
$script:DiskFrames = @{}

# Draws every disk as a selectable Disk Management style row (current partitions).
function Update-DiskRows {
    $ui.DiskRows.Children.Clear()
    $script:DiskFrames = @{}
    foreach ($d in @($script:DiskList | Where-Object { $_ })) {
        $state = if ($d.IsOffline) { Get-UiText 'Offline' } else { Get-UiText 'Online' }
        $style = if ($d.PartitionStyle -eq 'RAW') { Get-UiText 'Not initialized' } else { "Basic $($d.PartitionStyle)" }
        $parts = @()
        if ($RenderPreview) { $parts = $d.Parts }
        else { try { $parts = @(Get-OrclCurrentLayout -DiskNumber $d.Number) } catch { } }
        $serial = if ($d.SerialNumber) { " | $(Get-UiText 'serial') $($d.SerialNumber)" } else { '' }
        $status = if ($d.Eligible) { Get-UiText $d.Status } else { "LOCKED - $(Get-UiText $d.Status)" }
        $caption = '{0} | {1}{2} | {3}' -f $d.FriendlyName, $d.BusType, $serial, $status
        $row = New-LayoutRow -Header @(((Get-UiText 'Disk {0}') -f $d.Number), "$style | $($d.SizeText)", $state) -Parts $parts -DiskSize $d.Size -Caption $caption

        $frame = New-Object Windows.Controls.Border
        $frame.BorderThickness = New-Object Windows.Thickness 2
        $frame.CornerRadius = New-Object Windows.CornerRadius 6
        $frame.Padding = New-Object Windows.Thickness 6, 4, 6, 0
        $frame.Margin = New-Object Windows.Thickness 0, 0, 0, 6
        $frame.Child = $row
        $frame.Tag = $d
        if ($d.Eligible) {
            $frame.Cursor = [Windows.Input.Cursors]::Hand
            $frame.ToolTip = "Select disk $($d.Number). Flashing erases the entire disk. $($d.DataWarning)"
            $frame.Focusable = $true
            [Windows.Automation.AutomationProperties]::SetName($frame, "Select disk $($d.Number), $caption. $($d.DataWarning)")
            $frame.Add_KeyDown({
                    param($s, $e)
                    if (-not $script:Busy -and $e.Key -in 'Space','Return') {
                        $e.Handled = $true
                        Select-Disk $s.Tag
                    }
                })
            $frame.Add_MouseLeftButtonUp({ param($s, $e) if (-not $script:Busy) { Select-Disk $s.Tag } })
        }
        else {
            $frame.Opacity = 0.5
            $frame.ToolTip = "Locked: $($d.Status)"
        }
        $script:DiskFrames[$d.Number] = $frame
        [void]$ui.DiskRows.Children.Add($frame)
    }
    if (-not @($script:DiskList).Count) {
        [void]$ui.DiskRows.Children.Add((New-TextLine 'No disks found. Connect the SSD and click Refresh.' 12 'Normal' '#6B7280'))
    }
    Update-DiskSelectionStyle
    Update-LayoutPreview
}

function Update-DiskSelectionStyle {
    foreach ($number in @($script:DiskFrames.Keys)) {
        $f = $script:DiskFrames[$number]
        $sel = $script:SelectedDisk -and $script:SelectedDisk.Number -eq $number
        $f.BorderBrush = if ($sel) { New-Brush '#DC2626' } else { New-Brush '#00000000' }
        $f.Background = if ($sel) { New-Brush '#FEF2F2' } else { New-Brush '#00000000' }
    }
}

function Select-Disk {
    param($Disk)
    if (-not $Disk -or -not $Disk.Eligible) { return }
    $script:SelectedDisk = $Disk
    $ui.Confirm.Text = ''
    Update-DiskSelectionStyle
    Update-LayoutPreview
    Update-Ui
}

# Shows the planned layout for the selected disk under the disk rows.
function Update-LayoutPreview {
    $ui.AfterHost.Children.Clear()
    $disk = $script:SelectedDisk
    if (-not $disk -or -not $disk.Eligible) { return }
    $rec = Get-RecoverySize
    if (-not $rec) { $rec = 1024 }
    $img = $ui.Editions.SelectedItem
    $imgBytes = if ($img) { [long]$img.SizeBytes } else { [long]0 }
    $planned = @(Get-OrclPlannedLayout -DiskSize $disk.Size -RecoverySizeMB $rec -ImageBytes $imgBytes)
    $what = if ($img) { (Get-UiText '{0} ({1} image)') -f $img.Name, (Format-Size $img.SizeBytes) } else { Get-UiText 'load an image to see how much space Windows uses' }
    $row = New-LayoutRow -Header @(((Get-UiText 'Disk {0}') -f $disk.Number), "Basic GPT | $($disk.SizeText)", 'After flashing') -Parts $planned -DiskSize $disk.Size `
        -Caption ((Get-UiText 'AFTER FLASHING disk {0} - {1} (approximate sizes)') -f $disk.Number, $what)
    $frame = New-Object Windows.Controls.Border
    $frame.BorderThickness = New-Object Windows.Thickness 2
    $frame.BorderBrush = New-Brush '#16A34A'
    $frame.Background = New-Brush '#F0FDF4'
    $frame.CornerRadius = New-Object Windows.CornerRadius 6
    $frame.Padding = New-Object Windows.Thickness 6, 4, 6, 0
    $frame.Child = $row
    [void]$ui.AfterHost.Children.Add($frame)
}
#endregion

#region Settings

$script:SettingsPath = Join-Path (Get-OrclAppDataDir) 'settings.json'

function Read-Settings {
    $h = @{}
    try {
        $o = Get-Content -LiteralPath $script:SettingsPath -Raw -ErrorAction Stop | ConvertFrom-Json
        foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = $p.Value }
    }
    catch { }
    $h
}

function Save-Settings {
    if ($RenderPreview) { return }
    try {
        $script:Settings.Language = $script:Language
        $script:Settings.Theme = $ui.Theme.SelectedItem.Tag
        $script:Settings.Expert = [bool]$ui.Expert.IsChecked
        $script:Settings.Console = [bool]$ui.Console.IsExpanded
        $script:Settings.Maximized = $window.WindowState -eq "Maximized"
        if (-not $window.RestoreBounds.IsEmpty) {
            $script:Settings.Bounds = @($window.RestoreBounds.Left, $window.RestoreBounds.Top, $window.RestoreBounds.Width, $window.RestoreBounds.Height)
        }
        $script:Settings.WorkDir = $ui.WorkDir.Text.Trim()
        $script:Settings.DeviceName = $ui.DeviceProfile.SelectedItem.Content
        $script:Settings.RecoverySize = $ui.RecoverySize.Text.Trim()
        $dir = Split-Path -Parent $script:SettingsPath
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $tempPath = Join-Path $dir ("settings-" + [guid]::NewGuid().ToString("N") + ".tmp")
        try {
            [IO.File]::WriteAllText($tempPath, ($script:Settings | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($true))
            if ([IO.File]::Exists($script:SettingsPath)) {
                [IO.File]::Replace($tempPath, $script:SettingsPath, [NullString]::Value)
            }
            else { [IO.File]::Move($tempPath, $script:SettingsPath) }
        }
        finally { if ([IO.File]::Exists($tempPath)) { [IO.File]::Delete($tempPath) } }
    }
    catch { Add-Log "Settings could not be saved: $($_.Exception.Message)" 'warn' }
}

$script:Settings = if ($RenderPreview) { @{} } else { Read-Settings }

#endregion

#region Image finder and Microsoft download

$script:MsSync = [hashtable]::Synchronized(@{ Cancel = $false; Commands = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]') })
$script:MsWorker = $null
$script:MsState = $null
$script:MsDownloading = $false
$script:MsStatusText = (Get-UiText 'Not connected')
$script:MsStatusColor = '#9CA3AF'
$script:MsProductKey = ''
$script:Finder = $null
$script:ScanWorker = $null
$script:LocalImages = @()
$script:AutoPickOnScan = $false
$script:LibraryRoots = @()
$script:DuplicatesChecked = $false

function Start-Background {
    param([string]$Script, [object[]]$Arguments)
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($Script)
    foreach ($a in $Arguments) { [void]$ps.AddArgument($a) }
    @{ PS = $ps; Runspace = $rs; Handle = $ps.BeginInvoke() }
}

function Stop-Background {
    param($Job)
    if (-not $Job) { return }
    if (-not $Job.Handle.IsCompleted) { [void]$Job.Handle.AsyncWaitHandle.WaitOne(2000) }
    if (-not $Job.Handle.IsCompleted) { try { [void]$Job.PS.BeginStop($null, $null) } catch { }; return }
    try { $Job.PS.EndInvoke($Job.Handle) | Out-Null } catch { }
    $Job.PS.Dispose()
    $Job.Runspace.Dispose()
}

function Set-MsStatus {
    param([string]$Text, [string]$Color)
    $script:MsStatusText = $Text
    $script:MsStatusColor = $Color
    Update-FinderUi
}

function Update-FinderUi {
    if (-not $script:Finder) { return }
    $f = $script:Finder.ui
    $connected = [bool]$script:MsWorker
    $ready = $connected -and $script:MsState -and $script:MsState.Phase -eq 'ready'
    $f.MsStatus.Text = Get-UiText $script:MsStatusText
    $f.MsDot.Fill = New-Brush $script:MsStatusColor
    $f.MsConnect.IsEnabled = -not $connected
    $f.MsShow.IsEnabled = $connected
    $f.MsProduct.IsEnabled = $ready -and $f.MsProduct.Items.Count -gt 0 -and -not $script:MsDownloading
    $serialOk = $f.Serial.Text.Trim() -match '^[A-Za-z0-9]{8,20}$'
    $f.MsSearch.IsEnabled = $ready -and $f.MsProduct.SelectedItem -and $serialOk -and -not $script:MsDownloading
    $f.MsDownload.IsEnabled = $connected -and $f.MsResults.SelectedItem -and -not $script:MsDownloading
    $f.MsForget.IsEnabled = -not $script:MsDownloading
    $f.ExpectedHash.IsEnabled = -not $script:MsDownloading
    if (-not $script:MsDownloading) { $f.PauseDownload.Visibility = 'Collapsed' }
    $f.MsCancelDownload.Visibility = if ($script:MsDownloading) { 'Visible' } else { 'Collapsed' }
    $f.Rescan.IsEnabled = -not $script:ScanWorker
    $f.CompareHashes.IsEnabled = -not $script:ScanWorker
    $f.AddFolder.IsEnabled = -not $script:ScanWorker
    $f.ScanProgress.Visibility = if ($script:ScanWorker) { 'Visible' } else { 'Collapsed' }
    $f.ScanStatus.Text = if ($script:ScanWorker) { Get-UiText 'Searching drives...' } else { $usage = Get-OrclLibraryUsage -Items @($script:LocalImages)
        $summary = '{0} found | {1:N1} GB' -f $usage.Count, ($usage.TotalBytes/1GB)
        if ($script:DuplicatesChecked) { $summary += ' | {0:N1} GB duplicate' -f ($usage.DuplicateBytes/1GB) }
        $summary
    }
    $sel = $f.Results.SelectedItem
    $f.UseSelected.IsEnabled = [bool]($sel -and $sel.Usable) -and -not $script:Busy -and -not $script:MsDownloading
}

function Show-MsMessage {
    param([string]$Text, [string]$Color = '#991B1B')
    if (-not $script:Finder) { return }
    $m = $script:Finder.ui.MsMessage
    if ($Text) { $m.Text = $Text; $m.Foreground = New-Brush $Color; $m.Visibility = 'Visible' } else { $m.Visibility = 'Collapsed' }
}

function Start-MsSession {
    if ($script:MsWorker) { $script:MsSync.Commands.Enqueue(@{ Name = 'show' }); return }
    $script:MsSync.Cancel = $false
    $old = $null
    while ($script:MsSync.Commands.TryDequeue([ref]$old)) { }
    if (-not $ui.WorkDir.Text.Trim()) { Show-Message 'Choose a work folder first (step 1).' 'Warning' | Out-Null; return }
    $dir = Join-Path $ui.WorkDir.Text.Trim() 'downloads'
    $script:MsState = $null
    $script:MsProductKey = ''
    Set-MsStatus 'Opening Microsoft page...' '#F59E0B'
    $script:MsWorker = Start-Background -Arguments @($ModuleText, $script:Queue, $script:MsSync, $script:LogFile, $dir) -Script {
        param($ModuleText, $Queue, $Sync, $LogFile, $Dir)
        try {
            New-Module -Name FlashEngine -ScriptBlock ([scriptblock]::Create($ModuleText)) | Import-Module -Force
            Set-OrclHost -Sink $Queue -Control $Sync -LogFile $LogFile
            Invoke-OrclMsSession -DownloadDir $Dir
        }
        catch { $Queue.Enqueue([pscustomobject]@{ Kind = 'error'; Message = "Microsoft session: $($_.Exception.Message)"; Percent = -1; Data = $null }) }
        finally { $Queue.Enqueue([pscustomobject]@{ Kind = 'data'; Message = 'ms-ended'; Percent = -1; Data = $null }) }
    }.ToString()
    Update-FinderUi
}

function Stop-MsSession {
    param([int]$WaitMs = 6000)
    if (-not $script:MsWorker) { return }
    $script:MsSync.Cancel = $true
    [void]$script:MsWorker.Handle.AsyncWaitHandle.WaitOne($WaitMs)
}

function Update-MsState {
    param($State)
    $script:MsState = $State
    switch ($State.Phase) {
        'ready' { Set-MsStatus 'Signed in - choose the product and enter the serial number' '#16A34A' }
        'signing-in' { Set-MsStatus 'Signing in... finish in the Microsoft window' '#F59E0B' }
        'signed-out' { Set-MsStatus 'Click "Sign in" in the Microsoft window and sign in with your Microsoft account' '#F59E0B' }
        'elsewhere' { Set-MsStatus "The Microsoft window is on $($State.host) - go back to the recovery image page" '#F59E0B' }
        default { Set-MsStatus 'Loading Microsoft page...' '#F59E0B' }
    }
    if (-not $script:Finder) { return }
    $f = $script:Finder.ui

    $products = @($State.products | Where-Object { $_.value })
    $key = ($products | ForEach-Object { $_.value }) -join '|'
    if ($key -ne $script:MsProductKey) {
        $script:MsProductKey = $key
        $f.MsProduct.ItemsSource = $products
        $auto = if ($ui.DeviceProfile.SelectedIndex -eq 0) { Select-OrclMsProduct -Products $products -Arch (Get-RequiredArch) }
        $pick = $null
        if ($State.product) { $pick = $products | Where-Object { $_.value -eq $State.product } | Select-Object -First 1 }
        if (-not $pick -and $auto) { $pick = $products | Where-Object { $_.value -eq $auto } | Select-Object -First 1 }
        if ($pick) { $f.MsProduct.SelectedItem = $pick }
        if ($products.Count) { Add-Log ("Microsoft lists {0} products{1}" -f $products.Count, $(if ($pick) { "; selected '$($pick.text)'" } else { '' })) }
    }

    $links = @($State.links)
    $f.MsResults.ItemsSource = $links
    if ($links.Count -eq 1) { $f.MsResults.SelectedIndex = 0 }
    if ($State.error) { Show-MsMessage $State.error }
    elseif (-not $links.Count -and $State.results) { Show-MsMessage $State.results '#374151' }
    else { Show-MsMessage '' }
    Update-FinderUi
}

function Start-UpdateCheck {
    param([switch]$Automatic)
    if ($RenderPreview -or $script:UpdateWorker) { return }
    $script:UpdateWorker = Start-Background -Arguments @($ModuleText,$script:Queue,$AppVersion,[bool]$Automatic) -Script {
        param($Text,$Queue,$Current,$Auto)
        $data = @{Automatic=$Auto; Release=$null; Failure=$null}
        try {
            New-Module -Name FlashEngine -ScriptBlock ([scriptblock]::Create($Text)) | Import-Module -Force
            $data.Release = Get-OrclRelease $Current
        }
        catch { $data.Failure = $_.Exception.Message }
        $Queue.Enqueue([pscustomobject]@{Kind='data'; Message='update-check'; Data=$data; Percent=-1})
    }.ToString()
    Add-Log 'Checking GitHub releases...'
}

function Show-UpdateResult {
    param($Data)
    Stop-Background $script:UpdateWorker
    $script:UpdateWorker = $null
    if ($Data.Failure) {
        Add-Log "Update check: $($Data.Failure)" 'warn'
        if (-not $Data.Automatic) { Show-Message $Data.Failure 'Warning' | Out-Null }
        return
    }
    $release = $Data.Release
    if (-not $release.Newer) {
        if (-not $Data.Automatic) { Show-Message (Get-UiText 'You have the latest version.') | Out-Null }
        return
    }
    Add-Log "OrclSSDFlash $($release.Version) is available on GitHub."
    if ($script:Busy) { return }
    $prompt = "OrclSSDFlash $($release.Version)`n" + (Get-UiText 'Save the update and verify its SHA-256 against GitHub?')
    if ((Show-Message $prompt 'Question' 'YesNo') -ne 'Yes') { return }
    $save = [Microsoft.Win32.SaveFileDialog]::new()
    $save.Filter = 'Application|*.exe'
    $save.FileName = "OrclSSDFlash-$($release.Version).exe"
    if ($save.ShowDialog($window)) { Start-Worker 'update' @{Release=$release; Path=$save.FileName} }
}

function Invoke-DataEvent {
    param($Evt)
    switch ($Evt.Message) {
        'update-check' { Show-UpdateResult $Evt.Data }
        'ms-state' { Update-MsState $Evt.Data }
        'ms-error' {
            $script:MsDownloading = $false
            Update-Ui
            $script:TransferEvent = $null
            if ($script:Finder) {
                $script:Finder.ui.MsProgress.Visibility = 'Collapsed'
                $script:Finder.ui.MsProgressText.Text = ''
            }
            if (-not $script:Busy) {
                $ui.Status.Text = [string]$Evt.Data
                $ui.Progress.Value = 0
            }
            Update-FinderUi
            Show-MsMessage ([string]$Evt.Data)
            Add-Log ([string]$Evt.Data) 'warn'
        }
        'ms-download' {
            $d = $Evt.Data
            $wasDownloading = $script:MsDownloading
            $script:MsDownloading = $d.State -in 'inProgress','paused','verifying'
            if ($wasDownloading -ne $script:MsDownloading) { Update-Ui }
            $script:TransferEvent = if ($script:MsDownloading) { $Evt }
            $pct = if ($d.Total -gt 0) { [math]::Min(100.0, [math]::Max(0.0, 100.0 * $d.Received / $d.Total)) } else { 0 }
            $text = 'Downloading {0}: {1:N1} of {2:N1} GB' -f $d.Name, ($d.Received / 1GB), ($d.Total / 1GB)
            if ($d.State -eq 'paused') { $text = (Get-UiText 'Paused - resume when ready.') }
            if ($d.State -eq 'verifying') { $text = (Get-UiText 'Checking ZIP and calculating SHA-256...') }
            if ($d.State -eq 'inProgress' -and $d.SpeedBps -gt 0) {
                $text = '{0:N1}/{1:N1} GB | {2:N1} MB/s' -f ($d.Received/1GB), ($d.Total/1GB), ($d.SpeedBps/1MB)
                if ($d.EtaSeconds -ge 0) { $text += ' | {0:N0} min left' -f [math]::Ceiling($d.EtaSeconds/60) }
            }
            if ($d.State -eq 'completed') { $text = "Downloaded $($d.Name)" }
            if ($d.State -eq 'canceled') { $text = (Get-UiText 'Download cancelled.') }
            if ($d.State -eq 'inProgress') { Set-ConsoleProgress "Downloading $($d.Name)" $pct }
            if (-not $script:Busy) {
                $ui.Status.Text = $text
                $ui.Progress.Value = $pct
            }
            if ($script:Finder) {
                $f = $script:Finder.ui
                $f.MsProgressText.Text = $text
                $f.PauseDownload.Content = if ($d.State -eq 'paused') { Get-UiText 'Resume' } else { Get-UiText 'Pause' }
                $f.PauseDownload.Visibility = if ($d.CanPause -and $d.State -in 'inProgress','paused') { 'Visible' } else { 'Collapsed' }
                $f.MsProgress.Visibility = if ($script:MsDownloading) { 'Visible' } else { 'Collapsed' }
                $f.MsProgress.Value = $pct
            }
            Update-FinderUi
        }
        'ms-downloaded' {
            $script:MsDownloading = $false
            Update-Ui
            $path = [string]$Evt.Data
            Add-Log "Recovery image downloaded: $path" 'status'
            if ($script:Finder) { $script:Finder.Window.Close() }
            if ($script:Busy) {
                Add-Log "The app is busy; load $path when the current task finishes." 'warn'
                $script:PendingImage = $path
            }
            else {
                $ui.ImagePath.Text = $path
                Start-Prepare -NoPrompt
            }
        }
        'ms-ended' {
            Stop-Background $script:MsWorker
            $script:MsWorker = $null
            $script:MsState = $null
            $script:MsDownloading = $false
            Update-Ui
            $script:MsProductKey = ''
            if ($script:Finder) {
                $script:Finder.ui.MsProduct.ItemsSource = $null
                $script:Finder.ui.MsResults.ItemsSource = $null
                $script:Finder.ui.MsProgress.Visibility = 'Collapsed'
            }
            Set-MsStatus 'Not connected' '#9CA3AF'
        }
        'local-scan' {
            Stop-Background $script:ScanWorker
            $script:ScanWorker = $null
            $found = @($Evt.Data)
            $script:LocalImages = @(Add-MatchInfo $found)
            if ($script:Finder) { Update-LibraryFilter }
            if ($script:AutoPickOnScan) {
                $script:AutoPickOnScan = $false
                $good = @($script:LocalImages | Where-Object { $_.MatchText -eq 'Match' })
                if ($good.Count -eq 1 -and -not $ui.ImagePath.Text.Trim()) {
                    $ui.ImagePath.Text = $good[0].Path
                    Add-Log "Found recovery image $($good[0].Name) - selected it. Click Load image." 'status'
                }
                elseif (@($script:LocalImages | Where-Object Usable).Count) {
                    Add-Log ('Found {0} recovery image(s) on this PC. Use "Find / Download..." to pick one.' -f @($script:LocalImages | Where-Object Usable).Count)
                }
            }
            Update-FinderUi
        }
    }
}

function Add-MatchInfo {
    param([object[]]$Items)
    $need = Get-RequiredArch
    foreach ($i in @($Items | Where-Object { $_ })) {
        $match = if (-not $i.Valid) { 'Not usable' }
        elseif (-not $need) { 'OK' }
        elseif (-not $i.Architecture) { 'Check arch' }
        elseif (-not (Test-OrclArchitecture $need $i.Architecture)) { 'Wrong arch' }
        elseif (-not $i.Model -or -not $ui.DeviceProfile.SelectedItem.Content.StartsWith($i.Model + ' (', [StringComparison]::OrdinalIgnoreCase)) { 'Check model' }
        else { 'Match' }
        $i | Add-Member -Force -NotePropertyName MatchText -NotePropertyValue $match
        $i | Add-Member -Force -NotePropertyName Usable -NotePropertyValue ($i.Valid -and $match -ne 'Wrong arch')
        $i | Add-Member -Force -NotePropertyName SizeText -NotePropertyValue ('{0:N1} GB' -f ($i.SizeBytes / 1GB))
        $i
    }
}

function Update-LibraryFilter {
    if (-not $script:Finder) { return }
    $controls = $script:Finder.ui
    $term = $controls.LibraryFilter.Text.Trim()
    $controls.Results.ItemsSource = @($script:LocalImages | Where-Object {
        $fields = @($_.Model,$_.Architecture,$_.Build,$_.Language,$_.Name,$_.Path,$_.Kind) -join ' '
        $fields.IndexOf($term,[StringComparison]::OrdinalIgnoreCase) -ge 0
    })
}

function Start-LocalScan {
    param([object[]]$Roots, [switch]$AutoPick)
    if ($script:ScanWorker) { return }
    $script:AutoPickOnScan = [bool]$AutoPick
    foreach ($root in $Roots) {
        if (-not ($script:LibraryRoots | Where-Object { $_.Path -eq $root.Path })) { $script:LibraryRoots += $root }
    }
    $compare = $script:Finder -and $script:Finder.ui.CompareHashes.IsChecked
    $script:DuplicatesChecked = [bool]$compare
    $script:ScanWorker = Start-Background -Arguments @($ModuleText, $script:Queue, $script:LibraryRoots, $compare) -Script {
        param($ModuleText, $Queue, $Roots, $Compare)
        $res = @()
        try {
            New-Module -Name FlashEngine -ScriptBlock ([scriptblock]::Create($ModuleText)) | Import-Module -Force
            $res = @(Get-OrclImageLibrary)
            if ($Roots) {
                $res += @(Get-OrclImageLibrary -Roots $Roots)
                $res = @($res | Sort-Object -Property Path -Unique)
            }
            if ($Compare) { Set-OrclLibraryDuplicates -Items $res }
        }
        catch { $Queue.Enqueue([pscustomobject]@{ Kind = 'warn'; Message = "Image search failed: $($_.Exception.Message)"; Percent = -1; Data = $null }) }
        $Queue.Enqueue([pscustomobject]@{ Kind = 'data'; Message = 'local-scan'; Percent = -1; Data = $res })
    }.ToString()
    Update-FinderUi
}

function Show-Finder {
    $fw = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $finderXaml))
    $fw.Owner = $window
    Set-ThemeBrushes $fw
    Set-TranslatedControls @(Get-TranslatedControls $fw)
    $f = @{}
    foreach ($node in $finderXaml.SelectNodes('//*[@*[local-name()="Name"]]')) {
        $name = $node.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml')
        if ($name) { $f[$name] = $fw.FindName($name) }
    }
    $script:Finder = @{ Window = $fw; ui = $f }
    $f.Serial.Text = [string]$script:Settings.Serial

    $f.MsConnect.Add_Click({ Start-MsSession })
    $f.MsShow.Add_Click({ $script:MsSync.Commands.Enqueue(@{ Name = 'show' }) })
    $f.MsForget.Add_Click({
            if ((Show-Message 'Sign out and delete the saved Microsoft sign-in used by OrclSSDFlash?' 'Question' 'YesNo') -ne 'Yes') { return }
            Stop-MsSession
            try { Remove-OrclEdgeProfile; Add-Log 'Saved Microsoft sign-in removed.' 'status' }
            catch { Show-Message "Could not remove the saved sign-in yet (Edge may still be closing). Try again in a few seconds.`n`n$($_.Exception.Message)" 'Warning' | Out-Null }
        })
    $f.Serial.Add_TextChanged({ Update-FinderUi })
    $f.MsProduct.Add_SelectionChanged({ Update-FinderUi })
    $f.MsResults.Add_SelectionChanged({ Update-FinderUi })
    $f.MsSearch.Add_Click({
            $p = $script:Finder.ui.MsProduct.SelectedItem
            $serial = $script:Finder.ui.Serial.Text.Trim()
            $script:Settings.Serial = $serial
            Show-MsMessage ''
            $script:Finder.ui.MsResults.ItemsSource = $null
            $script:Finder.ui.MsProgressText.Text = (Get-UiText 'Searching Microsoft...')
            $script:MsSync.Commands.Enqueue(@{ Name = 'search'; ProductValue = $p.value; ProductText = $p.text; Serial = $serial })
        })
    $f.OfficialPage.Add_Click({
            Start-Process 'https://support.microsoft.com/en-us/surface-recovery-image'
        })
    $f.PauseDownload.Add_Click({
            $command = if ($script:Finder.ui.PauseDownload.Content -eq (Get-UiText 'Resume')) { 'resume-download' } else { 'pause-download' }
            $script:MsSync.Commands.Enqueue(@{ Name = $command })
        })
    $f.MsDownload.Add_Click({
            $expected = $script:Finder.ui.ExpectedHash.Text.Trim()
            if ($expected -and $expected -notmatch '^[a-fA-F0-9]{64}$') {
                Show-Message 'Enter 64 hexadecimal digits or leave SHA-256 empty.' 'Warning' | Out-Null
                return
            }
            $link = $script:Finder.ui.MsResults.SelectedItem
            if (-not $link) { return }
            $script:TransferEvent = $null
            Show-MsMessage ''
            $script:MsDownloading = $true
            $ui.Confirm.Clear()
            Update-Ui
            $script:Finder.ui.MsProgressText.Text = "Starting download: $($link.text)"
            $script:MsSync.Commands.Enqueue(@{ Name = 'download'; Url = $link.href; ExpectedHash = $expected })
            Update-FinderUi
        })
    $f.MsCancelDownload.Add_Click({ $script:MsSync.Commands.Enqueue(@{ Name = 'cancel-download' }) })
    $f.SerialHelp.Add_MouseLeftButtonUp({
            Show-Message ("Finding the Surface serial number`n`n" +
                "- Printed on the underside of the laptop (small text near the hinge).`n" +
                "- Works without an SSD: open Surface UEFI - hold Volume Up, press and release Power, keep holding Volume Up until the UEFI screen appears - then look under PC information.`n" +
                "- On the original box label.`n`nThe serial is 12 characters, letters and numbers.") | Out-Null
        })
    $f.Results.Add_SelectionChanged({ Update-FinderUi })
    $useLocal = {
        $sel = $script:Finder.ui.Results.SelectedItem
        if (-not $sel -or -not $sel.Usable -or $script:Busy -or $script:MsDownloading) { return }
        $ui.ImagePath.Text = $sel.Path
        $script:Finder.Window.Close()
        if (-not $script:Busy) { Start-Prepare }
    }
    $f.UseSelected.Add_Click($useLocal)
    $f.Results.Add_MouseDoubleClick($useLocal)
    $f.Rescan.Add_Click({ $script:LocalImages = @(); $script:Finder.ui.Results.ItemsSource = $null; Start-LocalScan })
    $f.AddFolder.Add_Click({
            $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
            $dlg.Description = (Get-UiText 'Search this folder (and 4 levels below) for recovery images')
            if ($dlg.ShowDialog() -eq 'OK') { Start-LocalScan -Roots @([pscustomobject]@{ Path = $dlg.SelectedPath; Depth = 4 }) }
        })
    $f.CloseFinder.Add_Click({ $script:Finder.Window.Close() })

    $script:LocalImages = @(Add-MatchInfo $script:LocalImages)
    $f.CompareHashes.IsChecked = $script:DuplicatesChecked
    $f.LibraryFilter.Add_TextChanged({ Update-LibraryFilter })
    Update-LibraryFilter
    if (-not $script:LocalImages -and -not $script:ScanWorker) { Start-LocalScan }
    if ($script:MsState) { Update-MsState $script:MsState }
    if ($script:MsDownloading -and $script:TransferEvent) { Invoke-DataEvent $script:TransferEvent }
    Update-FinderUi
    try { [void]$fw.ShowDialog() }
    finally {
        $script:Settings.Serial = $f.Serial.Text.Trim()
        $script:Finder = $null
    }
}

#endregion

#region Event handlers

$script:DarkColors = @{
    '#2563EB'='#8CBAFF'; '#111827'='#F1F5F9'; '#374151'='#DBEAFE'; '#4B5563'='#CBD5E1'; '#6B7280'='#B9C9DB'
    '#F3F4F6'='#101622'; '#FFFFFF'='#1C2637'; '#E5E7EB'='#37465E'; '#FEF2F2'='#3C242F'
    '#991B1B'='#FFB6B6'; '#FECACA'='#884057'; '#DC2626'='#FF8888'; '#F0FDF4'='#143730'
}
function Set-ThemeBrushes {
    param($View)
    $View.Resources['CanvasBrush'] = New-Brush '#F3F4F6'
    $View.Resources['CardBrush'] = New-Brush '#FFFFFF'
    $View.Resources['EdgeBrush'] = New-Brush '#E5E7EB'
    $View.Resources['InkBrush'] = New-Brush '#111827'
    $View.Resources['HintBrush'] = New-Brush '#6B7280'
    $View.Resources['DangerBrush'] = New-Brush '#991B1B'
    $View.Resources['AlertBrush'] = New-Brush '#FEF2F2'
    $View.Resources['AlertEdgeBrush'] = New-Brush '#FECACA'
}
function Update-Theme {
    $choice = $ui.Theme.SelectedItem.Tag
    $script:Dark = $choice -eq 'Dark'
    if ($choice -eq 'System') {
        $personalize = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction SilentlyContinue
        $script:Dark = $personalize.AppsUseLightTheme -eq 0
    }
    Set-ThemeBrushes $window
    Update-WorkFree
    Show-ImageInfo
    New-LayoutLegend
    Update-DiskRows
}
function Update-ExpertMode {
    $expert = [bool]$ui.Expert.IsChecked
    $ui.Advanced.Visibility = if ($expert) { 'Visible' } else { 'Collapsed' }
    $ui.Advanced.IsExpanded = $expert
    $ui.Console.IsExpanded = $expert
    $ui.CreateVhd.IsEnabled = $expert -and -not $script:Busy -and [bool]$ui.WorkDir.Text.Trim()
    if (-not $expert) {
        $ui.BootEx.IsChecked = $false
        $ui.RecoverySize.Text = '1024'
        if ($ui.ShowVirtual.IsChecked) {
            $ui.ShowVirtual.IsChecked = $false
            Update-Disks
        }
    }
}
function Restore-Window {
    $area = [Windows.SystemParameters]::WorkArea
    $window.MinWidth = [math]::Min($window.MinWidth, $area.Width)
    $window.MinHeight = [math]::Min($window.MinHeight, $area.Height)
    $window.Width = [math]::Min($window.Width, $area.Width)
    $window.Height = [math]::Min($window.Height, $area.Height)
    if ($RenderPreview) {
        $window.Height = if ($PreviewExpert) { 1300 } else { 940 }
        return
    }
    $bounds = $script:Settings.Bounds
    if ($bounds.Count -eq 4) {
        try {
            $rect = [Windows.Rect]::new($bounds[0], $bounds[1], $bounds[2], $bounds[3])
            if ($rect.Width -ge $window.MinWidth -and $rect.Height -ge $window.MinHeight -and $area.Contains($rect)) {
                $window.WindowStartupLocation = 'Manual'
                $window.Left = $rect.Left
                $window.Top = $rect.Top
                $window.Width = $rect.Width
                $window.Height = $rect.Height
            }
        } catch { }
    }
    if ($script:Settings.Maximized) { $window.WindowState = 'Maximized' }
}
Restore-Window
$script:Labels = @(Get-TranslatedControls $window)
$language = if ($RenderPreview) { $PreviewLanguage } else { $script:Settings.Language }
$ui.UiLanguage.SelectedIndex = if ($language -eq 'BG') { 1 } else { 0 }
$theme = if ($RenderPreview) { $PreviewTheme } else { $script:Settings.Theme }
$ui.Theme.SelectedIndex = switch ($theme) { 'Light' { 1 } 'Dark' { 2 } default { 0 } }
$ui.Expert.IsChecked = if ($RenderPreview) { [bool]$PreviewExpert } else { [bool]$script:Settings.Expert }
Update-ExpertMode
if ($script:Settings.ContainsKey('Console')) { $ui.Console.IsExpanded = [bool]$script:Settings.Console }
Set-ThemeBrushes $window
$ui.Theme.Add_SelectionChanged({ Update-Theme })
$ui.UiLanguage.Add_SelectionChanged({ Update-Language })
$ui.Expert.Add_Click({ Update-ExpertMode })
$ui.Expert.IsEnabled = -not $script:Busy

$ui.WorkDir.Text = if ($script:Settings.WorkDir) { [string]$script:Settings.WorkDir } else { Get-OrclDefaultWorkDir }
$catalogPath = Join-Path (Get-OrclAppDataDir) 'devices.json'
try { $profiles = if ($RenderPreview) { @(Read-OrclDeviceCatalog) } else { @(Read-OrclDeviceCatalog $catalogPath) } }
catch {
    Add-Log "Invalid devices.json: $($_.Exception.Message)" 'warn'
    $profiles = @(Read-OrclDeviceCatalog)
}
$ui.DeviceProfile.Items.Clear()
foreach ($profile in $profiles) {
    $item = New-Object Windows.Controls.ComboBoxItem
    $item.Content = $profile.Content
    $item.Tag = $profile.Tag
    $item.ToolTip = $profile.ToolTip
    [void]$ui.DeviceProfile.Items.Add($item)
}
$other = New-Object Windows.Controls.ComboBoxItem
$other.Content = 'Other Surface model (no architecture check)'
$other.Tag = ''
[void]$ui.DeviceProfile.Items.Add($other)
$ui.DeviceProfile.SelectedIndex = 0
if ($script:Settings.DeviceName) {
    foreach ($item in $ui.DeviceProfile.Items) {
        if ($item.Content -eq $script:Settings.DeviceName) { $ui.DeviceProfile.SelectedItem = $item }
    }
}
elseif ([string]$script:Settings.DeviceIndex -eq '1') { $ui.DeviceProfile.SelectedItem = $other }

if ($ui.Expert.IsChecked -and $script:Settings.RecoverySize) { $ui.RecoverySize.Text = [string]$script:Settings.RecoverySize }
Update-WorkFree

$ui.BrowseFile.Add_Click({
        $dlg = New-Object Microsoft.Win32.OpenFileDialog
        $dlg.Title = (Get-UiText 'Select the Surface recovery image')
        $dlg.Filter = 'Surface recovery image (*.zip;*.wim;*.swm;*.esd)|*.zip;*.wim;*.swm;*.esd|All files (*.*)|*.*'
        if ($dlg.ShowDialog($window)) { $ui.ImagePath.Text = $dlg.FileName }
    })

$ui.BrowseFolder.Add_Click({
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = (Get-UiText 'Select the extracted recovery image folder (or the recovery USB drive)')
        if ($dlg.ShowDialog() -eq 'OK') { $ui.ImagePath.Text = $dlg.SelectedPath }
    })

$ui.BrowseWork.Add_Click({
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = (Get-UiText 'Folder for the extracted image (about 20 GB free needed)')
        if ($dlg.ShowDialog() -eq 'OK') { $ui.WorkDir.Text = Join-Path $dlg.SelectedPath 'OrclSSDFlash-work' }
    })

$ui.ImagePath.Add_TextChanged({
        if ($script:Prepared -and $ui.ImagePath.Text.Trim() -ne $script:PreparedFor) { Reset-Prepared }
        $p = $ui.ImagePath.Text.Trim()
        $exists = $false
        if ($p -and -not $RenderPreview) { try { $exists = Test-Path -LiteralPath $p } catch { } }
        if ($exists -and -not $script:Prepared) {
            $ui.ImageInfo.Text = (Get-UiText 'Click Load image to read the image.')
        }
        Update-Ui
    })
$ui.WorkDir.Add_TextChanged({ $ui.Confirm.Text = ''; Update-WorkFree; Update-Ui })
$ui.Editions.Add_SelectionChanged({ $ui.Confirm.Text = ''; Show-ImageInfo; Update-Ui; Update-LayoutPreview })
$ui.DeviceProfile.ToolTip = $ui.DeviceProfile.SelectedItem.ToolTip
$ui.DeviceProfile.Add_SelectionChanged({
        $ui.DeviceProfile.ToolTip = $ui.DeviceProfile.SelectedItem.ToolTip
        $ui.Confirm.Text = ''
        Show-ImageInfo
        Update-Ui
    })

$ui.Confirm.Add_TextChanged({ Update-Ui })
foreach ($option in $ui.TakeOffline, $ui.Verify, $ui.BootEx) {
    $option.Add_Click({ $ui.Confirm.Clear() })
}
$ui.RecoverySize.Add_TextChanged({ $ui.Confirm.Text = ''; Update-Ui; Update-LayoutPreview })
$ui.Diagnostics.Add_Click({
        $disk = $script:SelectedDisk
        if ($RenderPreview -or $script:Busy -or -not $disk -or -not $disk.Eligible) { return }
        $prompt = (Get-UiText "Check disk {0} - {1} ({2}).`n`nInclude a short read-only test?`nYes - read three 1 MiB samples and show health counters.`nNo - show health counters only.") -f $disk.Number,$disk.FriendlyName,$disk.SizeText
        $choice = [Windows.MessageBox]::Show($window, $prompt, 'SSD health', 'YesNoCancel', 'Question', 'No')
        if ($choice -eq 'Cancel' -or $script:Busy -or $script:SelectedDisk -ne $disk) { return }
        $ui.Confirm.Text = ''
        $ui.Status.Text = (Get-UiText 'Reading drive health...')
        Start-Worker 'diagnostics' @{
            DiskNumber = [int]$disk.Number
            DiskFingerprint = $disk.Fingerprint
            SampleRead = ($choice -eq 'Yes')
        }
    })
$ui.Refresh.Add_Click({ Update-Disks })
$ui.ShowVirtual.Add_Click({ Update-Disks })

function Start-Prepare {
    param([switch]$NoPrompt)
    if ($script:Busy) { return }
    $path = $ui.ImagePath.Text.Trim().Trim('"')
    $ui.ImagePath.Text = $path
    $exists = $false
    try { $exists = Test-Path -LiteralPath $path } catch { }
    if (-not $exists) { Show-Message "File or folder not found:`n$path" 'Warning' | Out-Null; return }
    $work = $ui.WorkDir.Text.Trim()
    if (-not $work) { Show-Message 'Choose a work folder first.' 'Warning' | Out-Null; return }
    $script:PreparingFor = $path
    if (-not $NoPrompt -and $path -match '\.zip$' -and $work -match '\\OneDrive') {
        if ((Show-Message "The work folder is inside OneDrive, which will try to sync about 15 GB of extracted files.`n`nContinue anyway?" 'Warning' 'YesNo') -ne 'Yes') { return }
    }
    Reset-Prepared
    $script:Settings.LastImage = $path
    Add-Log "Loading image: $path" 'status'
    Start-Worker 'prepare' @{ Path = $path; WorkDir = $work }
}

$ui.Prepare.Add_Click({ Start-Prepare })
$ui.FindImage.Add_Click({ Show-Finder })

function Show-ServiceCenter {
    if ($script:Busy -or $RenderPreview) { return }
    [xml]$markup = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="Service center"
        Background="{DynamicResource CanvasBrush}" Foreground="{DynamicResource InkBrush}" Width="770" Height="525" MinWidth="610" MinHeight="410" WindowStartupLocation="CenterOwner">
  <DockPanel Margin="18">
    <StackPanel DockPanel.Dock="Top">
      <TextBlock Text="Deployment profiles" FontSize="17" FontWeight="SemiBold"/>
      <WrapPanel Margin="0,8,0,10">
        <ComboBox x:Name="Profiles" Width="220" IsEditable="True" ToolTip="Enter a profile name"/>
        <Button x:Name="Save" Content="Save current settings" Margin="8,0" Padding="10,5"/>
        <Button x:Name="Load" Content="Apply profile" Padding="10,5"/>
      </WrapPanel>
      <TextBlock x:Name="Target" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap"/>
      <WrapPanel x:Name="Tools" Margin="0,8,0,14">
        <Button Tag="Inspect" Content="Inspect" Padding="10,6"/>
        <Button Tag="ExportDrivers" Content="Export drivers" Margin="8,0" Padding="10,6"/>
        <Button Tag="RepairBoot" Content="Repair boot files" Padding="10,6"/>
        <Button Tag="RepairRecovery" Content="Repair WinRE" Margin="8,0" Padding="10,6"/>
      </WrapPanel>
      <TextBlock Text="Deployment history" FontSize="17" FontWeight="SemiBold" Margin="0,0,0,8"/>
    </StackPanel>
    <WrapPanel DockPanel.Dock="Bottom" Margin="0,12,0,0">
      <Button x:Name="HistoryExport" Content="Export history" Padding="10,6"/>
      <Button x:Name="SupportExport" Content="Save diagnostic ZIP" Margin="10,0" Padding="10,6"/>
      <Button x:Name="Reports" Content="Open reports folder" Padding="10,6"/>
      <Button Content="Close" Margin="10,0" IsCancel="True" Padding="10,6"/>
    </WrapPanel>
    <ListView x:Name="History"><ListView.View><GridView>
      <GridViewColumn Header="Date (UTC)" Width="190" DisplayMemberBinding="{Binding Timestamp}"/>
      <GridViewColumn Header="Disk" Width="50" DisplayMemberBinding="{Binding DiskNumber}"/>
      <GridViewColumn Header="Status" Width="85" DisplayMemberBinding="{Binding Status}"/>
      <GridViewColumn Header="Image" Width="330" DisplayMemberBinding="{Binding Image}"/>
    </GridView></ListView.View></ListView>
  </DockPanel>
</Window>
'@
    $dialog = [Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new($markup))
    Set-ThemeBrushes $dialog
    Set-TranslatedControls @(Get-TranslatedControls $dialog)
    $dialog.Owner = $window
    $dialog.MaxHeight = [Windows.SystemParameters]::WorkArea.Height
    $disk = $script:SelectedDisk
    $tools = $dialog.FindName('Tools')
    $tools.IsEnabled = $disk -and $disk.Eligible
    $dialog.FindName('Target').Text = if ($tools.IsEnabled) { "Disk $($disk.Number) | $($disk.FriendlyName) | $($disk.SerialNumber)" } else { Get-UiText 'Select a disk in the main window to use offline tools.' }
    $dialog.FindName('History').ItemsSource = @(Get-OrclHistory)
    $profiles = $dialog.FindName('Profiles')
    $profiles.ItemsSource = @($script:Settings.Profiles | Where-Object { $_ } | ForEach-Object Name)
    $dialog.FindName('Save').Add_Click({
        $name = $profiles.Text.Trim()
        if ($name.Length -lt 1 -or $name.Length -gt 48) { [void][Windows.MessageBox]::Show($dialog,(Get-UiText 'Enter a name of 1 to 48 characters.')); return }
        if ($null -eq (Get-RecoverySize)) {
            [void][Windows.MessageBox]::Show($dialog,(Get-UiText 'Enter a valid recovery partition size before saving.'))
            return
        }
        $profile = [pscustomobject]@{
            BootEx=[bool]$ui.BootEx.IsChecked
            Name=$name; Device=$ui.DeviceProfile.SelectedItem.Content; Image=$ui.ImagePath.Text
            Verify=$ui.Verify.IsChecked; RecoverySize=(Get-RecoverySize); Offline=$ui.TakeOffline.IsChecked
        }
        $script:Settings.Profiles = @($script:Settings.Profiles | Where-Object { $_ -and $_.Name -ne $name }) + @($profile)
        Save-Settings
        $profiles.ItemsSource = @($script:Settings.Profiles | ForEach-Object Name)
        $profiles.SelectedItem = $name
    })
    $dialog.FindName('Load').Add_Click({
        if ($script:Busy) { $dialog.Close(); return }
        $profile = $script:Settings.Profiles | Where-Object Name -eq $profiles.Text | Select-Object -First 1
        if (-not $profile) { return }
        $model = $ui.DeviceProfile.Items | Where-Object Content -eq $profile.Device | Select-Object -First 1
        if (-not $model) { [void][Windows.MessageBox]::Show($dialog,(Get-UiText 'The saved device profile is unavailable.')); return }
        $ui.DeviceProfile.SelectedItem = $model
        $ui.BootEx.IsChecked = [bool]$profile.BootEx
        $ui.Verify.IsChecked = [bool]$profile.Verify
        $ui.TakeOffline.IsChecked = [bool]$profile.Offline
        $ui.RecoverySize.Text = [string]$profile.RecoverySize
        $ui.ImagePath.Text = [string]$profile.Image
        $ui.Confirm.Clear()
        Update-Disks
        $dialog.Close()
    })
    $dialog.FindName('Reports').Add_Click({
        $path = Join-Path (Get-OrclAppDataDir) 'reports'
        [void][IO.Directory]::CreateDirectory($path)
        Start-Process explorer.exe -ArgumentList ('"{0}"' -f $path)
    })
    foreach ($button in $tools.Children) {
        $button.Add_Click({
            param($sender,$eventArgs)
            if ($script:Busy -or $script:SelectedDisk -ne $disk) { $dialog.Close(); return }
            $params = @{ Action=$sender.Tag; DiskNumber=$disk.Number; Fingerprint=$disk.Fingerprint; ProtectedPaths=@(Get-ProtectedPaths) }
            if ($sender.Tag -eq 'ExportDrivers') {
                $folder = New-Object Windows.Forms.FolderBrowserDialog
                try {
                    if ($folder.ShowDialog() -ne 'OK') { return }
                    $params.Destination = $folder.SelectedPath
                }
                finally { $folder.Dispose() }
            }
            if ($sender.Tag -like 'Repair*') {
                $question = (Get-UiText '{0} will modify disk {1}, {2}, serial {3}. Continue?') -f $sender.Content,$disk.Number,$disk.FriendlyName,$disk.SerialNumber
                if ([Windows.MessageBox]::Show($dialog,$question,(Get-UiText 'Confirm repair'),'YesNo','Warning','No') -ne 'Yes') { return }
            }
            if ($script:Busy -or $script:SelectedDisk -ne $disk) { $dialog.Close(); return }
            $dialog.Close()
            $ui.Confirm.Clear()
            Start-Worker 'service' $params
        })
    }
    foreach ($name in 'HistoryExport','SupportExport') {
        $dialog.FindName($name).Add_Click({
            param($sender,$eventArgs)
            $save = New-Object Microsoft.Win32.SaveFileDialog
            $history = $sender.Name -eq 'HistoryExport'
            $save.Filter = if ($history) { 'CSV|*.csv|JSON|*.json|HTML|*.html' } else { 'Diagnostic archive|*.zip' }
            if (-not $save.ShowDialog($dialog)) { return }
            try {
                if ($history) { Export-OrclHistory -Path $save.FileName | Out-Null }
                else { Export-OrclDiagnostics -Path $save.FileName | Out-Null }
                [void][Windows.MessageBox]::Show($dialog,"Saved $($save.FileName)")
            }
            catch { [void][Windows.MessageBox]::Show($dialog,$_.Exception.Message) }
        })
    }
    [void]$dialog.ShowDialog()
}

$ui.ServiceCenter.Add_Click({ Show-ServiceCenter })
$ui.CreateVhd.Add_Click({
        if ($script:Busy -or $RenderPreview) { return }
        if ((Show-Message "Create and attach a new expandable 64 GB VHDX in the work folder? Keep enough space for the test image." 'Question' 'YesNo') -eq 'Yes') {
            if ($script:Busy -or -not $ui.CreateVhd.IsEnabled) { return }
            $ui.Confirm.Text = ''
            Start-Worker 'vhd' @{ Directory = $ui.WorkDir.Text.Trim() }
        }
    })
$ui.DryRun.Add_Click({
        if ($script:Busy -or $RenderPreview -or -not $ui.DryRun.IsEnabled) { return }
        $ui.Confirm.Text = ''
        Start-Worker 'dry' @{
            DiskNumber = $script:SelectedDisk.Number
            DiskFingerprint = $script:SelectedDisk.Fingerprint
            Prepared = $script:Prepared
            RequiredArch = Get-RequiredArch
            Index = $ui.Editions.SelectedItem.Index
            WorkDir = $ui.WorkDir.Text.Trim()
            RecoverySizeMB = Get-RecoverySize
            UseBootEx = [bool]$ui.BootEx.IsChecked
            Verify = [bool]$ui.Verify.IsChecked
            KeepExtracted = $true
            AllowVirtual = [bool]$ui.ShowVirtual.IsChecked
        }
    })
$ui.Flash.Add_Click({
        if ($RenderPreview -or $script:Busy -or -not $ui.Flash.IsEnabled) { return }
        $disk = $script:SelectedDisk
        $img = $ui.Editions.SelectedItem
        if (-not $disk -or -not $img -or -not $script:Prepared) { return }
        $msg = (Get-UiText "ALL DATA on this disk will be permanently erased:`n`n    Disk {0}: {1}`n    {2}, {3}, serial {4}`n`nIt will receive:`n    {5}`n`nContinue?") -f `
            $disk.Number, $disk.FriendlyName, $disk.SizeText, $disk.BusType, $disk.SerialNumber, $img.Label
        if ($disk.DataWarning) { $msg = (Get-UiText $disk.DataWarning) + "`n`n" + $msg }
        if ((Show-Message $msg 'Warning' 'YesNo') -ne 'Yes') { $ui.Confirm.Text = ''; return }
        # Modal dialogs still process device notifications and completed downloads.
        if ($script:Busy -or -not $ui.Flash.IsEnabled -or $script:SelectedDisk -ne $disk -or $ui.Editions.SelectedItem -ne $img) { return }
        Add-Log ("Flashing disk {0} ({1}) with {2}" -f $disk.Number, $disk.FriendlyName, $img.Label) 'status'
        Start-Worker 'flash' @{
            RequiredArch = Get-RequiredArch
            Prepared        = $script:Prepared
            DiskNumber      = [int]$disk.Number
            DiskFingerprint = $disk.Fingerprint
            Index           = [int]$img.Index
            WorkDir         = $ui.WorkDir.Text.Trim()
            RecoverySizeMB  = (Get-RecoverySize)
            UseBootEx       = [bool]$ui.BootEx.IsChecked
            Verify          = [bool]$ui.Verify.IsChecked
            KeepExtracted   = $true
            KeepOnline      = -not [bool]$ui.TakeOffline.IsChecked
            AllowVirtual    = [bool]$ui.ShowVirtual.IsChecked
        }
    })

$ui.Cancel.Add_Click({
        $current = $script:Worker
        $text = if ($script:Mode -eq 'flash') { "Stop flashing now?`n`nThe SSD will be left incomplete and must be flashed again." } else { Get-UiText 'Stop the current operation?' }
        if ((Show-Message $text 'Question' 'YesNo') -eq 'Yes' -and $current -and $current -eq $script:Worker) {
            $script:Sync.Cancel = $true
            $ui.Status.Text = (Get-UiText 'Cancelling...')
            $ui.Cancel.IsEnabled = $false
        }
    })

$ui.CopyLog.Add_Click({ $t = Get-ConsoleText; if ($t.Trim()) { try { [Windows.Clipboard]::SetText($t) } catch { Add-Log "Clipboard is busy: $($_.Exception.Message)" 'warn' } } })
$ui.ClearLog.Add_Click({ $ui.Log.Document.Blocks.Clear(); $script:ProgressRun = $null })
$ui.OpenLogs.Add_Click({
        $dir = Split-Path -Parent $script:LogFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Start-Process explorer.exe -ArgumentList "`"$dir`""
    })
$ui.GetImage.Add_Click({ Show-Finder })
function Show-Guide {
    if ($script:Busy -or $RenderPreview) { return }
    [xml]$guideXml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Width="560" Height="390"
        WindowStartupLocation="CenterOwner" ResizeMode="CanResize" MinWidth="460" MinHeight="330"
        Background="{DynamicResource CanvasBrush}" Foreground="{DynamicResource InkBrush}" FontFamily="Segoe UI" FontSize="14">
    <DockPanel Margin="24">
        <StackPanel DockPanel.Dock="Bottom">
            <CheckBox x:Name="Auto" Content="Check GitHub for new releases at startup" Foreground="{DynamicResource InkBrush}" Margin="0,8,0,16"/>
            <DockPanel LastChildFill="False">
                <Button x:Name="Check" Content="Check for updates" DockPanel.Dock="Left" Padding="10,6"/>
                <Button x:Name="Next" DockPanel.Dock="Right" MinWidth="88" Padding="10,6" IsDefault="True"/>
                <Button x:Name="Back" DockPanel.Dock="Right" MinWidth="88" Padding="10,6" Margin="0,0,8,0" Content="Back"/>
            </DockPanel>
        </StackPanel>
        <ComboBox x:Name="Locale" DockPanel.Dock="Top" HorizontalAlignment="Right" Width="74" AutomationProperties.Name="Language">
            <ComboBoxItem Content="EN"/><ComboBoxItem Content="BG"/>
        </ComboBox>
        <ScrollViewer VerticalScrollBarVisibility="Auto">
            <StackPanel>
                <TextBlock x:Name="Heading" TextWrapping="Wrap" FontSize="22" FontWeight="SemiBold" Margin="0,8,0,12"/>
                <TextBlock x:Name="Body" TextWrapping="Wrap" LineHeight="22"/>
            </StackPanel>
        </ScrollViewer>
    </DockPanel>
</Window>
'@
    $guide = [Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new($guideXml))
    $guide.Owner = $window
    Set-ThemeBrushes $guide
    $pages = @(
        ,@('Choose a recovery image','Select the exact Surface model and processor. Find the Microsoft recovery ZIP using the device serial number, or open a local ZIP, WIM, ESD or SWM. Select Load image and check the edition and architecture.')
        ,@('Check the target drive','Connect the SSD and select it by model, size and serial number. Health shows the available drive counters. Use Dry run to review the commands. Expert mode includes virtual disk testing and deployment options.')
        ,@('Write and verify','Back up the selected drive first. Typing ERASE and confirming the write removes all its partitions and files. Review the report before installing the SSD. For USB, use Safely Remove Hardware or shut down the PC before unplugging.')
    )
    $guideLabels = @(Get-TranslatedControls $guide)
    $state = @{ Page=0; Manual=$false }
    $auto = $guide.FindName('Auto')
    $auto.IsChecked = $script:Settings.CheckUpdates -is [bool] -and $script:Settings.CheckUpdates
    $locale = $guide.FindName('Locale')
    $locale.SelectedIndex = $ui.UiLanguage.SelectedIndex
    $drawPage = {
        Set-TranslatedControls $guideLabels
        $guide.Title = Get-UiText 'Welcome to OrclSSDFlash'
        $guide.FindName('Heading').Text = '{0}/3   {1}' -f ($state.Page + 1), (Get-UiText $pages[$state.Page][0])
        $guide.FindName('Body').Text = Get-UiText $pages[$state.Page][1]
        $guide.FindName('Back').IsEnabled = $state.Page -gt 0
        $guide.FindName('Next').Content = if ($state.Page -eq 2) { Get-UiText 'Finish' } else { Get-UiText 'Next' }
    }
    $locale.Add_SelectionChanged({ $ui.UiLanguage.SelectedIndex = $locale.SelectedIndex; & $drawPage })
    $guide.FindName('Back').Add_Click({ $state.Page--; & $drawPage })
    $guide.FindName('Next').Add_Click({
            if ($state.Page -eq 2) { $guide.Close(); return }
            $state.Page++
            & $drawPage
        })
    $guide.FindName('Check').Add_Click({ $state.Manual = $true; $guide.Close() })
    & $drawPage
    [void]$guide.ShowDialog()
    $script:Settings.CheckUpdates = [bool]$auto.IsChecked
    $script:Settings.GuideSeen = $true
    Save-Settings
    if ($state.Manual) { Start-UpdateCheck }
}


$ui.Help.Add_Click({ Show-Guide })

$window.Add_Closing({
        param($sender, $e)
        if ($script:Busy) {
            $current = $script:Worker
            $text = if ($script:Mode -eq 'flash') { "Flashing is in progress. Cancel it and exit?`n`nThe SSD will be left incomplete." } else { Get-UiText 'An operation is in progress. Cancel it and exit?' }
            $e.Cancel = $true
            if ((Show-Message $text 'Warning' 'YesNo') -eq 'Yes' -and $current -and $current -eq $script:Worker) {
                $script:Sync.Cancel = $true
                $script:CloseWhenDone = $true
                $ui.Status.Text = 'Cancelling, will close when stopped...'
            }
            return
        }
        if ($script:MsDownloading) {
            if ((Show-Message 'A recovery image is still downloading. Stop the download and exit?' 'Warning' 'YesNo') -ne 'Yes') { $e.Cancel = $true; return }
        }
        if ($RenderPreview) { return }
        if ($script:Busy) { $e.Cancel = $true; return }
        Stop-Background $script:ScanWorker
        Stop-Background $script:UpdateWorker
        Stop-MsSession -WaitMs 4000
        Save-Settings
        if ($ui.CleanupOnExit.IsChecked) {
            foreach ($source in $script:SessionImages) {
                try { Remove-OrclExtractedImage $source }
                catch { Write-UiLogFile "Work folder retained: $($_.Exception.Message)" }
            }
        }
    })

# Refresh the disk list shortly after any device arrival/removal (WM_DEVICECHANGE).
$deviceTimer = New-Object Windows.Threading.DispatcherTimer
$deviceTimer.Interval = [TimeSpan]::FromMilliseconds(1500)
$deviceTimer.Add_Tick({
        $deviceTimer.Stop()
        if ($script:Busy) { $script:DiskRefreshPending = $true }
        else { Update-Disks }
    })
$window.Add_SourceInitialized({
        $hwnd = (New-Object Windows.Interop.WindowInteropHelper $window).Handle
        $src = [Windows.Interop.HwndSource]::FromHwnd($hwnd)
        $src.AddHook([Windows.Interop.HwndSourceHook] {
                param($h, $msg, $wParam, $lParam, [ref]$handled)
                if (-not $RenderPreview -and $msg -eq 0x0219) {
                    if ($script:Busy) { $script:DiskRefreshPending = $true }
                    else { $deviceTimer.Stop(); $deviceTimer.Start() }
                }
                [IntPtr]::Zero
            })
    })

$pump = New-Object Windows.Threading.DispatcherTimer
$pump.Interval = [TimeSpan]::FromMilliseconds(100)
$pump.Add_Tick({ Invoke-QueuePump })

#endregion

Update-Language
if (-not $RenderPreview) { Add-Log "OrclSSDFlash $AppVersion started. Log file: $script:LogFile" }
if ($RenderPreview) {
    $demoNumber = if ($PreviewDisk -ge 0) { $PreviewDisk } else { 1 }
    $demoImage = [pscustomobject]@{ Index=1; Label='Windows 11 Home (ARM64)'; Name='Windows 11 Home'; Architecture='arm64'; SizeBytes=22GB; Languages=@('en-US') }
    $ui.ImagePath.Text = 'D:\Recovery\SurfaceLaptop7_ARM64.zip'
    $ui.WorkDir.Text = 'D:\Recovery\Work'
    $script:Prepared = [pscustomobject]@{Images=@($demoImage); Extracted=$false}
    $script:PreparedFor = $ui.ImagePath.Text
    $ui.Editions.ItemsSource = @($demoImage)
    $ui.Editions.SelectedIndex = 0
    $ui.Status.Text = (Get-UiText 'Preview with sample data')
    $script:DiskList = @([pscustomobject]@{
        Number=$demoNumber; FriendlyName='Example NVMe 2230'; BusType='USB'; PartitionStyle='RAW'; Size=512GB; SizeText='512 GB'
        SerialNumber='DEMO-001'; Eligible=$true; Status='Available'; IsOffline=$false
        Parts=@([pscustomobject]@{ Role='free'; Offset=0; Size=512GB; Name='Not initialized' })
    })
    Update-Theme
    Add-Log "Preview - Example NVMe 2230 / 512 GB / USB" "status"
    Add-Log "Sample layout - EFI / MSR / Windows / Recovery"
    Select-Disk $script:DiskList[0]
}
else {
    Update-Theme
    Update-Disks
}
Update-LayoutPreview
Update-Ui
if (-not $RenderPreview) {
    Add-Log 'Looking for Surface recovery images on this PC...'
    Start-LocalScan -AutoPick
}

if ($RenderPreview) {
    $window.ShowInTaskbar = $false
    $window.ShowActivated = $false
    $window.WindowStartupLocation = "Manual"
    $window.Left = -30000
    $window.Show()
    $window.UpdateLayout()
    $w = [int]$window.Content.ActualWidth
    $h = [int]$window.Content.ActualHeight
    $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap $w, $h, 96, 96, ([Windows.Media.PixelFormats]::Pbgra32)
    $bmp.Render($window.Content)
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
    $fs = [IO.File]::Create($RenderPreview)
    try { $enc.Save($fs) } finally { $fs.Dispose() }
    $window.Close()
    return
}

$window.Add_ContentRendered({
        if ($script:StartupHandled) { return }
        $script:StartupHandled = $true
        if ($script:Settings.GuideSeen -ne $true) { Show-Guide }
        elseif ($script:Settings.CheckUpdates -is [bool] -and $script:Settings.CheckUpdates) { Start-UpdateCheck -Automatic }
    })
$pump.Start()
try { [void]$window.ShowDialog() }
finally {
    $pump.Stop()
    if ($script:Worker -and -not $script:Worker.Handle.IsCompleted) {
        $script:Sync.Cancel = $true
        [void]$script:Worker.Handle.AsyncWaitHandle.WaitOne(30000)
    }
}
