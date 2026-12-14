# Windows PowerShell 5.1. Only the UI runspace owns this state.
Set-StrictMode -Version Latest
$script:Dashboard = $null
Import-Module (Join-Path $PSScriptRoot 'Antigravity.Quota.psm1')

function New-AntigravityWindow {
    param($Owner)
    [xml]$markup = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Token Rader — Antigravity 用量仪表盘" WindowStartupLocation="CenterOwner"
        Width="1130" Height="805" MinWidth="960" MinHeight="695"
        Background="#0B1016" Foreground="#ECF4F2" FontFamily="Segoe UI, Microsoft YaHei UI"
        TextOptions.TextFormattingMode="Display" FontSize="13">
  <Window.Resources>
    <Style x:Key="Number" TargetType="TextBlock">
      <Setter Property="FontSize" Value="20"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Margin" Value="0,5,0,0"/>
    </Style>
    <Style x:Key="CellText" TargetType="TextBlock">
      <Setter Property="Padding" Value="9,7"/>
      <Setter Property="TextTrimming" Value="CharacterEllipsis"/>
      <Setter Property="ToolTip" Value="{Binding RelativeSource={RelativeSource Self},Path=Text}"/>
    </Style>
  </Window.Resources>
  <DockPanel Margin="20">
    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,16">
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
        <CheckBox x:Name="Auto" Content="每 5 分钟自动刷新" Margin="0,0,16,0" IsChecked="False"/>
        <Button x:Name="Rates" Content="计费标准…" VerticalAlignment="Center" Margin="0,0,8,0"/>
        <Button x:Name="Refresh" Content="立即刷新" VerticalAlignment="Center" Background="#173C35"/>
      </StackPanel>
      <StackPanel>
        <TextBlock Text="Antigravity" FontSize="23" FontWeight="SemiBold"/>
        <TextBlock Text="本地用量  ·  模型标价折算参考（非订阅账单）" Foreground="{DynamicResource MutedBrush}"/>
      </StackPanel>
    </DockPanel>
    <Border DockPanel.Dock="Top" Style="{DynamicResource CardStyle}" Padding="16,12" Margin="0,0,0,12">
      <DockPanel>
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="Start" Content="开始计算"/>
          <Button x:Name="View" Content="查看本次" Margin="8,0"/>
          <Button x:Name="End" Content="结束计算"/>
        </StackPanel>
        <StackPanel>
          <TextBlock x:Name="Measurement" Text="尚未开始测量" Foreground="{DynamicResource AccentBrush}" FontSize="15"/>
          <TextBlock Text="本次测量覆盖全部平台、模型、项目和会话，不受历史筛选影响。" Foreground="{DynamicResource MutedBrush}" Margin="0,4,0,0"/>
        </StackPanel>
      </DockPanel>
    </Border>
    <Grid DockPanel.Dock="Top" Margin="0,0,0,12" x:Name="Filters">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="155"/><ColumnDefinition Width="116"/>
        <ColumnDefinition Width="*"/><ColumnDefinition Width="*"/><ColumnDefinition Width="1.25*"/>
      </Grid.ColumnDefinitions>
      <ComboBox x:Name="Range" SelectedIndex="0" Margin="0,0,8,0" ToolTip="日期按本地时间统计">
        <ComboBoxItem Content="最近 24 小时" Tag="24h"/>
        <ComboBoxItem Content="最近 7 天" Tag="7d"/>
        <ComboBoxItem Content="全部历史" Tag="all"/>
        <ComboBoxItem x:Name="Current" Content="本次测量" Tag="measurement" IsEnabled="False"/>
      </ComboBox>
      <ComboBox x:Name="Platform" Grid.Column="1" SelectedIndex="0" Margin="0,0,8,0">
        <ComboBoxItem Content="全部平台" Tag=""/>
        <ComboBoxItem Content="App" Tag="App"/>
        <ComboBoxItem Content="IDE" Tag="IDE"/>
        <ComboBoxItem Content="CLI" Tag="CLI"/>
      </ComboBox>
      <ComboBox x:Name="Model" Grid.Column="2" Margin="0,0,8,0" ToolTip="{Binding SelectedItem, RelativeSource={RelativeSource Self}}"/>
      <ComboBox x:Name="Project" Grid.Column="3" Margin="0,0,8,0" ToolTip="{Binding SelectedItem, RelativeSource={RelativeSource Self}}"/>
      <ComboBox x:Name="Session" Grid.Column="4" ToolTip="{Binding SelectedItem, RelativeSource={RelativeSource Self}}"/>
    </Grid>
    <TextBlock DockPanel.Dock="Top" x:Name="Scope" Text="选择范围后点击「立即刷新」，读取本地用量并载入筛选项。" TextTrimming="CharacterEllipsis"
               ToolTip="{Binding Text, RelativeSource={RelativeSource Self}}" Margin="0,0,0,10" Foreground="#C6D4D9"/>
    <Border DockPanel.Dock="Top" Style="{DynamicResource CardStyle}" Padding="16,12" Margin="0,0,0,14">
      <UniformGrid Rows="2" Columns="4">
        <StackPanel><TextBlock Text="总 Token"/><TextBlock x:Name="Total" Style="{StaticResource Number}" Foreground="{DynamicResource AccentBrush}" Text="—"/></StackPanel>
        <StackPanel><TextBlock Text="调用次数"/><TextBlock x:Name="Calls" Style="{StaticResource Number}" Text="—"/></StackPanel>
        <StackPanel><TextBlock Text="工具调用"/><TextBlock x:Name="Tools" Style="{StaticResource Number}" Text="—"/></StackPanel>
        <StackPanel><TextBlock Text="美元参考"/><TextBlock x:Name="Cost" Style="{StaticResource Number}" Foreground="{DynamicResource BlueBrush}" Text="—"/></StackPanel>
        <StackPanel Margin="0,9,0,0"><TextBlock Text="未缓存输入"/><TextBlock x:Name="Uncached" Style="{StaticResource Number}" Text="—"/></StackPanel>
        <StackPanel Margin="0,9,0,0"><TextBlock Text="缓存读取"/><TextBlock x:Name="Cached" Style="{StaticResource Number}" Text="—"/></StackPanel>
        <StackPanel Margin="0,9,0,0"><TextBlock Text="输入缓存占比"/><TextBlock x:Name="Ratio" Style="{StaticResource Number}" Text="—"/></StackPanel>
        <StackPanel Margin="0,9,0,0"><TextBlock Text="输出"/><TextBlock x:Name="Output" Style="{StaticResource Number}" Text="—"/></StackPanel>
      </UniformGrid>
    </Border>
    <DockPanel DockPanel.Dock="Bottom" Margin="0,6,0,0">
      <Button DockPanel.Dock="Right" x:Name="Quota" Content="5 小时 / 周额度手动反推…" IsEnabled="False"/>
      <CheckBox DockPanel.Dock="Left" x:Name="UseCli" Content="手动操作时查询 CLI 额度" Margin="0,0,14,0" IsChecked="False"/>
      <TextBlock x:Name="CliNote" Text="默认仅本地统计。5 分钟自动刷新不查额度。" VerticalAlignment="Center" TextWrapping="Wrap" Foreground="{DynamicResource MutedBrush}"/>
    </DockPanel>
    <ScrollViewer DockPanel.Dock="Bottom" x:Name="CliPanel" Visibility="Collapsed" MaxHeight="117" VerticalScrollBarVisibility="Auto">
      <TextBlock x:Name="CliValues" TextWrapping="Wrap" Foreground="#C6D4D9" Margin="0,6,0,0" LineHeight="21"/>
    </ScrollViewer>
    <TextBlock DockPanel.Dock="Bottom" x:Name="Status" Foreground="{DynamicResource AccentBrush}" TextWrapping="Wrap"
               TextTrimming="CharacterEllipsis" MaxHeight="46" ToolTip="{Binding Text, RelativeSource={RelativeSource Self}}" Margin="0,10,0,0"/>
    <DataGrid x:Name="Models" AutoGenerateColumns="False" CanUserSortColumns="False" IsReadOnly="True">
      <DataGrid.Columns>
        <DataGridTextColumn Header="模型" Binding="{Binding Model}" Width="*" MinWidth="165" ElementStyle="{StaticResource CellText}"/>
        <DataGridTextColumn Header="调用" Binding="{Binding Calls}" ElementStyle="{StaticResource CellText}"/>
        <DataGridTextColumn Header="未缓存输入" Binding="{Binding Uncached}" ElementStyle="{StaticResource CellText}"/>
        <DataGridTextColumn Header="缓存读取" Binding="{Binding Cached}" ElementStyle="{StaticResource CellText}"/>
        <DataGridTextColumn Header="缓存占比" Binding="{Binding Ratio}" ElementStyle="{StaticResource CellText}"/>
        <DataGridTextColumn Header="输出" Binding="{Binding Output}" ElementStyle="{StaticResource CellText}"/>
        <DataGridTextColumn Header="总 Token" Binding="{Binding Total}" ElementStyle="{StaticResource CellText}"/>
        <DataGridTextColumn Header="工具" Binding="{Binding Tools}" ElementStyle="{StaticResource CellText}"/>
        <DataGridTextColumn Header="美元参考" Binding="{Binding Cost}" ElementStyle="{StaticResource CellText}"/>
      </DataGrid.Columns>
    </DataGrid>
  </DockPanel>
</Window>
'@
    $window = [Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new($markup))
    $window.Owner = $Owner
    $window.Resources.MergedDictionaries.Add($Owner.Resources)
    return $window
}

function Format-AntigravityRow {
    param($Row)
    $display = [ordered]@{Model = [string]$Row.Model; Ratio = '—'; Cost = '—'}
    foreach ($name in 'Total','Calls','Tools','Cached','Uncached','Output') {
        $display[$name] = '—'
        if ($null -eq $Row.$name -or ($Row.Calls -le 0 -and $Row.$name -le 0)) { continue }
        if (-not $Row.CacheComplete -and $name -in 'Cached','Uncached') { continue }
        $display[$name] = '{0:N0}' -f $Row.$name
    }
    $inputs = [double]$Row.Cached + [double]$Row.Uncached
    if ($Row.CacheComplete -and $null -ne $Row.Cached -and $null -ne $Row.Uncached -and $inputs -gt 0) {
        $display.Ratio = '{0:P1}' -f ($Row.Cached / $inputs)
    }
    if ($Row.PricedCalls -gt 0 -and $null -ne $Row.Cost) {
        $display.Cost = if ($Row.Cost -gt 0 -and $Row.Cost -lt 0.000001) { '< $0.000001' } else { '${0:N6}' -f $Row.Cost }
        if (-not $Row.PricingComplete -or -not $Row.CacheComplete) { $display.Cost += '（部分）' }
    }
    return [pscustomobject]$display
}

function Set-AntigravityChoices {
    param($Control, $Label, $Values)
    $selected = if ($Control.SelectedIndex -gt 0) { [string]$Control.SelectedItem } else { '' }
    # Do not silently widen a query when the current result no longer contains the selected value.
    $choices = @($Label) + @($Values | Where-Object { $_ })
    if ($selected -and $choices -cnotcontains $selected) { $choices += $selected }
    $Control.ItemsSource = $choices
    $Control.SelectedIndex = if ($selected) { [array]::IndexOf($choices, $selected) } else { 0 }
}

function Show-AntigravityRates {
    $doc = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $script:Dashboard.Root 'antigravity-pricing.json') | ConvertFrom-Json
    $table = foreach ($m in $doc.models) {
        $scope = if ($m.PSObject.Properties['longContextThreshold']) { '≤ {0:N0} 输入' -f $m.longContextThreshold }
                 elseif ($m.PSObject.Properties['regularRatesAfter']) { '早于 ' + $m.regularRatesAfter.from + ' UTC' }
                 else { '标准' }
        [pscustomobject]@{Model=$m.id;Scope=$scope;Input=$m.input;Cached=$m.cachedInput;Output=$m.output}
        if ($m.PSObject.Properties['longContextThreshold']) {
            [pscustomobject]@{Model=$m.id;Scope=('> {0:N0} 输入' -f $m.longContextThreshold);Input=$m.longInput;Cached=$m.longCachedInput;Output=$m.longOutput}
        }
        if ($m.PSObject.Properties['regularRatesAfter']) {
            $later=$m.regularRatesAfter
            [pscustomobject]@{Model=$m.id;Scope=($later.from+' UTC 起');Input=$later.input;Cached=$later.cachedInput;Output=$later.output}
        }
    }
    [xml]$xaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    Title="Antigravity · 模型标价折算参考" WindowStartupLocation="CenterOwner" Background="#0B1016" Foreground="#ECF4F2" Width="870" Height="540">
  <DockPanel Margin="16">
    <TextBlock DockPanel.Dock="Top" x:Name="Note" Margin="0,0,0,10" TextWrapping="Wrap"/>
    <DataGrid x:Name="RatesGrid" AutoGenerateColumns="False" IsReadOnly="True" CanUserSortColumns="False">
      <DataGrid.Columns>
        <DataGridTextColumn Header="模型" Binding="{Binding Model}" Width="*" MinWidth="230"/>
        <DataGridTextColumn Header="适用范围" Binding="{Binding Scope}" Width="180"/>
        <DataGridTextColumn Header="未缓存输入" Binding="{Binding Input}" Width="110"/>
        <DataGridTextColumn Header="缓存读取" Binding="{Binding Cached}" Width="110"/>
        <DataGridTextColumn Header="输出" Binding="{Binding Output}" Width="95"/>
      </DataGrid.Columns>
    </DataGrid>
  </DockPanel>
</Window>
'@
    $dialog=[Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new($xaml))
    $dialog.Owner=$script:Dashboard.Window
    $dialog.Resources.MergedDictionaries.Add($dialog.Owner.Resources)
    $dialog.FindName('Note').Text="每百万 Token 的美元参考 · 核对日期 $($doc.verifiedAt) · 缓存写入并入未缓存输入，不是套餐账单"
    $dialog.FindName('RatesGrid').ItemsSource=@($table)
    [void]$dialog.ShowDialog()
}

function Get-AntigravityManualEstimate {
    param($Result, [string]$Group, [string]$StartRemaining, [string]$EndRemaining, [int]$Hours)
    if ($Group -notin 'gemini','claude' -or $Hours -notin 5,168) { return '不支持的额度组或窗口' }
    if ($Result.Skipped -gt 0) { return '存在日志缺口，不能反推' }
    if (($Result.EndedAt - $Result.StartedAt).TotalHours -ge $Hours) { return '测量时长已跨重置周期' }
    $values = foreach ($value in $StartRemaining,$EndRemaining) {
        $s = $value.Trim().TrimEnd('%','％').Trim()
        if ($s -notmatch '^[0-9]{1,3}(\.[0-9]{1,8})?$' -or [decimal]$s -gt 100) { return '请填写 0–100 的剩余百分比' }
        [decimal]$s
    }
    $delta = $values[0]-$values[1]
    if ($delta -le 0) { return '剩余额度未下降或发生重置' }
    $amount = 0.0
    foreach ($row in $Result.Models) {
        if ($row.Model -notmatch '^(gemini|claude)-') { return '有调用无法确定额度组' }
        if ($row.Model -notlike ($Group+'-*')) { continue }
        if (!$row.PricingComplete -or !$row.CacheComplete) { return '本组价格或缓存数据不完整' }
        $amount += $row.Cost
    }
    if ($amount -le 0) { return '该组无可计价用量' }
    return ('已用 {0}% → {1}% · 区间 {2}% · 总额约 ${3:N4}' -f (100-$values[0]),(100-$values[1]),$delta,($amount*100/$delta))
}

function Show-AntigravityQuota {
    $snapshot = $script:Dashboard.LastMeasurement
    if ($null -eq $snapshot) { return }
    [xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="本次测量 · 手动额度反推"
        Width="805" SizeToContent="Height" ResizeMode="NoResize" WindowStartupLocation="CenterOwner"
        Background="#0B1016" Foreground="#ECF4F2" FontSize="13" FontFamily="Segoe UI, Microsoft YaHei UI">
  <StackPanel Margin="20">
    <TextBlock x:Name="Dates" FontSize="16" Foreground="#59E1C2"/>
    <TextBlock Margin="0,10" TextWrapping="Wrap" Text="填写 Antigravity 在上述起点和终点显示的剩余百分比。仅适用于同一账号、同一模型组、未重置且无其他设备或额外额度消耗的区间。无对应额度可留空。"/>
    <StackPanel x:Name="Rows"/>
    <CheckBox x:Name="Confirm" Margin="0,10" Content="确认所填数据与测量起止对应，且符合上述条件"/>
    <DockPanel>
      <Button x:Name="Estimate" DockPanel.Dock="Right" Content="按实际差值反推" IsEnabled="False"/>
      <TextBlock VerticalAlignment="Center" Foreground="#91A3AE" Text="仅用本机可观察的模型标价折算，不是套餐账单。关闭后不保存输入。"/>
    </DockPanel>
  </StackPanel>
</Window>
'@
    $dialog = [Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new($xaml))
    $dialog.Owner = $script:Dashboard.Window
    $dialog.Resources.MergedDictionaries.Add($dialog.Owner.Resources)
    $dialog.FindName('Dates').Text = '{0:yyyy-MM-dd HH:mm:ss} → {1:yyyy-MM-dd HH:mm:ss}' -f $snapshot.StartedAt,$snapshot.EndedAt
    $lines = foreach ($group in 'Gemini','Claude') {
        foreach ($hours in 5,168) {
            $line=[Windows.Controls.StackPanel]::new()
            $line.Orientation='Horizontal'
            $line.Margin='0,5'
            $label=[Windows.Controls.TextBlock]::new()
            $label.Text=$group + $(if($hours -eq 5){' · 5 小时'}else{' · 每周'})
            $label.Width=115
            [void]$line.Children.Add($label)
            $boxes = foreach ($name in '起点剩余 %','终点剩余 %') {
                $hint=[Windows.Controls.TextBlock]::new()
                $hint.Text=$name
                [void]$line.Children.Add($hint)
                $box=[Windows.Controls.TextBox]::new()
                $box.Width=60
                $box.Margin='4,0,10,0'
                $box.MaxLength=14
                [void]$line.Children.Add($box)
                $box
            }
            $result=[Windows.Controls.TextBlock]::new()
            $result.Foreground='#59E1C2'
            $result.Width=345
            $result.TextWrapping='Wrap'
            [void]$line.Children.Add($result)
            foreach($box in $boxes){ $box.Tag=$result; $box.Add_TextChanged({param($sender,$eventArgs) $sender.Tag.Text=''}) }
            [void]$dialog.FindName('Rows').Children.Add($line)
            @{Group=$group;Hours=$hours;Start=$boxes[0];End=$boxes[1];Result=$result}
        }
    }
    $button=$dialog.FindName('Estimate')
    $dialog.FindName('Confirm').Add_Checked({$button.IsEnabled=$true})
    $dialog.FindName('Confirm').Add_Unchecked({$button.IsEnabled=$false; foreach($item in $lines){$item.Result.Text=''}})
    $button.Add_Click({
        foreach($item in $lines){
            $item.Result.Text=if($item.Start.Text -or $item.End.Text){
                Get-AntigravityManualEstimate $snapshot $item.Group $item.Start.Text $item.End.Text $item.Hours
            }else{''}
        }
    })
    [void]$dialog.ShowDialog()
}

function Set-AntigravityResult {
    param($Result, $Query)
    $ui = $script:Dashboard.UI
    $summary = Format-AntigravityRow $Result.Total
    $rows = @($Result.Models | ForEach-Object { Format-AntigravityRow $_ })
    $dates = foreach ($time in $Result.StartedAt, $Result.EndedAt) {
        if ($null -ne $time -and $time -ne [DateTimeOffset]::MinValue) { ([DateTimeOffset]$time).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss') }
        elseif ($Query.Range -eq 'all') { '全部历史' } else { '未提供' }
    }
    $scope = if ($Query.Range -eq 'measurement') { '本次测量 · 全部范围' } else {
        @($ui.Range.SelectedItem.Content, $ui.Platform.SelectedItem.Content, $ui.Model.SelectedItem,
            $ui.Project.SelectedItem, $ui.Session.SelectedItem) -join ' · '
    }
    $notes = @("文件 $($Result.FileCount)")
    if ($Result.Total.Calls -gt 0) {
        $notes += "已计价 $($Result.Total.PricedCalls) / $($Result.Total.Calls) 次"
        if (-not $Result.Total.CacheComplete) { $notes += '缓存拆分数据不完整' }
    } else { $notes += '没有匹配的调用数据' }
    if ($Result.Skipped -gt 0) { $notes += "已跳过 $($Result.Skipped) 项，仅显示可用部分" }
    if ($null -ne $Result.PSObject.Properties['Warnings']) { $notes += @($Result.Warnings | Where-Object { $_ }) }
    Set-AntigravityChoices $ui.Model '全部模型' $Result.ModelNames
    Set-AntigravityChoices $ui.Project '全部项目' $Result.Projects
    Set-AntigravityChoices $ui.Session '全部会话' $Result.Sessions
    $ui.Scope.Text = ($dates -join ' — ') + '   |   ' + $scope
    foreach ($name in 'Total','Calls','Tools','Cached','Uncached','Output','Cost','Ratio') {
        $ui[$name].Text = $summary.$name
    }
    $ui.Models.ItemsSource = $rows
    $ui.Status.Text = $notes -join '  ·  '
    $script:Dashboard.LastMeasurement = if ($Query.Range -eq 'measurement') { $Result } else { $null }
}

function Update-AntigravityControls {
    $state = $script:Dashboard
    $ui = $state.UI
    $idle = $null -eq $state.Job
    $started = $null -ne $state.Baseline
    $running = $started -and $null -eq $state.EndBoundary
    $ui.Filters.IsEnabled = $idle
    $ui.Refresh.IsEnabled = $idle
    $ui.UseCli.IsEnabled = $idle
    $ui.Start.IsEnabled = $idle -and -not $running
    $ui.View.IsEnabled = $idle -and $started
    $ui.End.IsEnabled = $idle -and $running
    $ui.Quota.IsEnabled = $idle -and $null -ne $state.LastMeasurement -and $ui.Range.SelectedItem -eq $ui.Current
    $ui.Current.IsEnabled = $started
    foreach ($name in 'Platform','Model','Project','Session') {
        $ui[$name].IsEnabled = $ui.Range.SelectedItem -ne $ui.Current
    }
    if ($started) {
        $from = ([DateTimeOffset]$state.Baseline.At).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
        $ui.Measurement.Text = if ($running) { "测量中   $from 起" } else {
            $to = ([DateTimeOffset]$state.EndBoundary.At).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
            "已结束   $from — $to"
        }
    }
}

$script:ReadUsage = {
    param($Root, $Action, $Query, $SourceRoot, $Quota)
    $ErrorActionPreference = 'Stop'
    Import-Module (Join-Path $Root 'Antigravity.Core.psm1') -Force
    $boundary = $null
    if ($Action -in 'Start','End' -or ($Query.Range -eq 'measurement' -and !$Query.EndBoundary)) {
        $boundary = Get-AntigravityBoundary -SourceRoot $SourceRoot
    }
    if ($Quota.Enabled) {
        try {
            Import-Module (Join-Path $Root 'Antigravity.Quota.psm1')
            Import-Module (Join-Path $Root 'Antigravity.Cli.psm1')
            $raw = Get-AntigravityCliUsage -CliPath $Quota.CliPath
            $at = [DateTimeOffset]::Now
            $stable = $false
            if ($boundary) {
                $after = Get-AntigravityBoundary -SourceRoot $SourceRoot
                $stable = $boundary.SameFiles($after)
                if ($Action -eq 'Start') { $boundary = $after }
                $at = $boundary.At
            }
            $Quota.Snapshot = ConvertFrom-AntigravityQuota -Json $raw -At $at -Stable $stable
        } catch {
            $Quota.Failure = if ($_.Exception.Message.StartsWith('CLI：')) { $_.Exception.Message } else { '额度查询或解析失败' }
        } finally { $raw = $null }
    }
    if ($Action -in 'Start','End') { return $boundary }
    if ($Query.Range -eq 'measurement' -and $null -eq $Query.EndBoundary) {
        $Query.EndBoundary = $boundary
        if ($null -eq $Query.EndBoundary.At) { throw 'No preview boundary' }
    }
    Get-AntigravityUsage @Query -SourceRoot $SourceRoot
}

function Start-AntigravityRead {
    param([string]$Action = 'Auto')
    $state = $script:Dashboard
    if ($null -eq $state -or $null -ne $state.Job) { return }
    $ui = $state.UI
    $worker = $null
    try {
        if ($Action -in 'View','End') { $ui.Range.SelectedItem = $ui.Current }
        $range = $ui.Range.SelectedItem
        $query = @{
            Range = $range.Tag; Day = [datetime]::Today
            Platform = ''; Model = ''; Project = ''; Session = ''
            Baseline = $null; EndBoundary = $null
        }
        if ($query.Range -eq 'measurement') {
            $query.Baseline = $state.Baseline
            $query.EndBoundary = $state.EndBoundary
        } else {
            if ($query.Range -eq 'day') { $query.Day = $range.DataContext }
            $query.Platform = [string]$ui.Platform.SelectedItem.Tag
            foreach ($name in 'Model','Project','Session') {
                if ($ui[$name].SelectedIndex -gt 0) { $query[$name] = [string]$ui[$name].SelectedItem }
            }
        }
        $worker = [powershell]::Create()
        # Only explicit user actions can query quota. Never attach a fresh snapshot to a frozen end.
        $live = $Action -eq 'Start' -or !$query.EndBoundary
        $quota = @{ Enabled = $ui.UseCli.IsChecked -and $live -and $Action -in 'Start','View','End','Refresh'
                    Snapshot = $null; Failure = ''; CliPath = $state.CliPath }
        [void]$worker.AddScript($script:ReadUsage.ToString()).AddArgument($state.Root).AddArgument($Action).AddArgument($query).AddArgument($state.SourceRoot).AddArgument($quota)
        $state.Job = @{ Worker = $worker; Action = $Action; Query = $query; Quota = $quota; Handle = $worker.BeginInvoke() }
        $state.Poll.Start()
        $ui.Status.Text = if ($Action -in 'Start','End') { '正在记录测量边界…' } else { '正在读取本地用量，完成后更新下方结果…' }
        if ($quota.Enabled) { $ui.Status.Text += ' 正在查询 CLI 额度…' }
    } catch {
        if ($null -eq $state.Job -and $null -ne $worker) { $worker.Dispose() }
        $ui.Status.Text = '无法启动后台读取，请重试。'
    }
    Update-AntigravityControls
}

function Update-AntigravityQuotaPanel {
    param($State, $Job)
    $ui = $State.UI
    if (!$ui.UseCli.IsChecked) { return }
    $quota = $Job.Quota
    if ($Job.Action -eq 'Start') {
        $State.StartQuota = $quota.Snapshot
        $State.EndQuota = $null
        $ui.CliPanel.Visibility = 'Collapsed'
        $ui.CliValues.Text = ''
        $State.QuotaTime = ''
    } elseif ($Job.Action -eq 'End') {
        $State.EndQuota = $quota
    } elseif ($Job.Query.EndBoundary -and $State.EndBoundary) {
        $quota = $State.EndQuota
    }
    if (!$quota -or !$quota.Enabled) { return }
    if (!$quota.Snapshot) {
        $ui.CliNote.Text = $quota.Failure + $(if ($State.QuotaTime) { " · 上次快照 $($State.QuotaTime)" } else { ' · 可手动填写' })
        return
    }
    $lines = Format-AntigravityQuota $quota.Snapshot $State.StartQuota $State.LastMeasurement
    $State.QuotaTime = $quota.Snapshot.At.ToLocalTime().ToString('MM-dd HH:mm:ss')
    $ui.CliNote.Text = "CLI 快照 $($State.QuotaTime) · 不随定时刷新更新"
    $ui.CliValues.Text = $lines
    $ui.CliPanel.Visibility = 'Visible'
}

function Complete-AntigravityRead {
    param($Timer)
    $state = $Timer.Tag
    $job = $state.Job
    if ($null -eq $job -or -not $job.Handle.IsCompleted) { return }
    $Timer.Stop()
    $state.Job = $null
    $ui = $state.UI
    try {
        $result = $job.Worker.EndInvoke($job.Handle)
        if ($state -ne $script:Dashboard) { return }
        if ($job.Worker.HadErrors -or $result.Count -ne 1) { throw 'Incomplete result' }
        if ($job.Action -in 'Start','End') {
            if ($null -eq $result[0].At) { throw 'Invalid boundary' }
            # Commit the boundary before any rendering or query. A retry must reuse this endpoint.
            if ($job.Action -eq 'Start') {
                $state.Baseline = $result[0]
                $state.LastMeasurement = $null
                $state.EndBoundary = $null
                $ui.Current.IsEnabled = $true
                $ui.Range.SelectedItem = $ui.Current
                $ui.Status.Text = '已记录起点。点击「查看本次」读取测量结果。'
            } else {
                $state.EndBoundary = $result[0]
            }
        } else {
            Set-AntigravityResult $result[0] $job.Query
        }
        try { Update-AntigravityQuotaPanel $state $job }
        catch { $ui.CliNote.Text = '额度显示失败 · 不影响本地统计' }
        if ($job.Action -eq 'End') { Start-AntigravityRead 'View' }
    } catch {
        if ($state -eq $script:Dashboard) {
            $ui.Status.Text = if ($job.Action -in 'Start','End') { '测量边界记录失败，请核对测量状态后重试。' }
                else { '本次读取或显示失败，未更新结果。请检查本地数据是否可读后重试。' }
        }
    } finally {
        $job.Worker.Dispose()
        if ($state -eq $script:Dashboard) { Update-AntigravityControls }
        else {
            $Timer.Tag = $null
            if ('AgUsage' -as [type]) { [AgUsage]::ClearCache() }
        }
    }
}

function Select-AntigravityCliPath {
    param($Owner)
    $default = [IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'),'agy\bin\agy.exe')
    if ([IO.File]::Exists($default)) { return '' }
    $picker = [Microsoft.Win32.OpenFileDialog]::new()
    $picker.Title = '默认位置未找到 CLI，请选择 Google 签名的 agy.exe'
    $picker.Filter = 'Antigravity CLI (agy.exe)|agy.exe'
    $picker.CheckFileExists = $true
    $picker.DereferenceLinks = $false
    if ($picker.ShowDialog($Owner) -eq $true) { return $picker.FileName }
    return $null
}

function Show-AntigravityDashboard {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Owner, [Parameter(Mandatory)][string]$Root,
          [string]$SourceRoot = (Join-Path $HOME '.gemini'))
    if ($null -ne $script:Dashboard) {
        $window = $script:Dashboard.Window
        if ($window.WindowState -eq 'Minimized') { $window.WindowState = 'Normal' }
        [void]$window.Activate()
        return
    }
    $window = New-AntigravityWindow $Owner
    $ui = @{}
    foreach ($name in 'Refresh','Auto','Measurement','Start','View','End','Filters','Range','Current',
            'Platform','Model','Project','Session','Scope','Total','Calls','Tools','Cached','Uncached',
            'Output','Ratio','Cost','Models','Status','Quota','UseCli','CliNote','CliPanel','CliValues') {
        $ui[$name] = $window.FindName($name)
    }
    foreach ($daysAgo in 0..6) {
        $item = [Windows.Controls.ComboBoxItem]::new()
        $item.Tag = 'day'
        $item.DataContext = [datetime]::Today.AddDays(-$daysAgo)
        $item.Content = $item.DataContext.ToString('yyyy-MM-dd')
        [void]$ui.Range.Items.Add($item)
    }
    Set-AntigravityChoices $ui.Model '全部模型' @()
    Set-AntigravityChoices $ui.Project '全部项目' @()
    Set-AntigravityChoices $ui.Session '全部会话' @()
    $poll = [Windows.Threading.DispatcherTimer]::new()
    $poll.Interval = [TimeSpan]::FromMilliseconds(100)
    $poll.Add_Tick({ param($sender,$eventArgs) Complete-AntigravityRead $sender })
    $auto = [Windows.Threading.DispatcherTimer]::new()
    $auto.Interval = [TimeSpan]::FromMinutes(5)
    $auto.Add_Tick({ Start-AntigravityRead 'Auto' })
    $ui.UseCli.Add_Checked({
        $s = $script:Dashboard
        $notice = @'
请确认已安装官方 Antigravity CLI 1.5.28+，并用与 App 相同的订阅账号登录。默认位置未找到时，请选择本机 Google 签名的 agy.exe。测量中请勿切换账号。

手动开始、查看本次、结束或立即刷新时，仪表盘会检查版本并调用 agy usage --json。CLI 使用自己的登录访问 Google 查询额度，可能生成自身日志。查询不发送模型提示，不读取你的对话或认证文件。自动刷新、已冻结测量的复查均不查询。

仅在本窗口内保留额度快照。关闭选项即清除。其他设备或共享额度消耗可能影响美元估算。是否启用？
'@
        if ([Windows.MessageBox]::Show($s.Window,$notice,'使用官方 CLI 查询订阅额度','YesNo','Question','No') -ne 'Yes') {
            $s.UI.UseCli.IsChecked = $false
            return
        }
        try { $path = Select-AntigravityCliPath $s.Window } catch { $path = $null }
        if ($null -eq $path) {
            $s.UI.UseCli.IsChecked = $false
            return
        }
        $s.CliPath = $path
        $s.UI.CliNote.Text = '开始新测量可按起止额度反推；立即刷新可查看当前额度。'
    })
    $ui.UseCli.Add_Unchecked({
        $s = $script:Dashboard
        $s.StartQuota = $s.EndQuota = $null
        $s.CliPath = ''
        $s.QuotaTime = $s.UI.CliValues.Text = ''
        $s.UI.CliPanel.Visibility = 'Collapsed'
        $s.UI.CliNote.Text = '默认仅本地统计。5 分钟自动刷新不查额度。'
    })
    $ui.Auto.Add_Checked({ $script:Dashboard.Auto.Start() })
    $ui.Auto.Add_Unchecked({ $script:Dashboard.Auto.Stop() })
    $ui.Refresh.Add_Click({ Start-AntigravityRead 'Refresh' })
    $ui.Start.Add_Click({ Start-AntigravityRead 'Start' })
    $ui.View.Add_Click({ Start-AntigravityRead 'View' })
    $ui.End.Add_Click({ Start-AntigravityRead 'End' })
    $ui.Quota.Add_Click({ Show-AntigravityQuota })
    $window.FindName('Rates').Add_Click({
        try { Show-AntigravityRates } catch { $script:Dashboard.UI.Status.Text='无法载入 Antigravity 价格表。' }
    })
    $ui.Range.Add_SelectionChanged({ Update-AntigravityControls })
    $window.Add_Closed({
        $state = $script:Dashboard
        $script:Dashboard = $null
        $state.Auto.Stop()
        if ('AgUsage' -as [type]) { [AgUsage]::ClearCache() }
        if ($null -ne $state.Job) {
            # Only this window's poller may dispose the old worker after it stops.
            try { [void]$state.Job.Worker.BeginStop($null, $null) } catch {}
        } else { $state.Poll.Tag = $null }
    })
    $script:Dashboard = @{
        Window = $window; UI = $ui; Root = $Root; SourceRoot = $SourceRoot; Poll = $poll; Auto = $auto
        Job = $null; Baseline = $null; EndBoundary = $null; LastMeasurement = $null
        StartQuota = $null; EndQuota = $null; QuotaTime = ''; CliPath = ''
    }
    $poll.Tag = $script:Dashboard
    try {
        Update-AntigravityControls
        $window.Show()
    } catch {
        $script:Dashboard = $null
        throw
    }
}

Export-ModuleMember -Function Show-AntigravityDashboard
