using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace MuseWindowsVM
{
    internal static class Program
    {
        [STAThread]
        private static void Main(string[] args)
        {
            string config = null;
            if (args.Length >= 2 && args[0] == "--config") config = args[1];
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new MainForm(config));
        }
    }

    public sealed class MainForm : Form
    {
        private const string PowerShellPath = @"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe";
        private readonly string vmName;
        private readonly string configPath;
        private readonly string resourceScriptPath;
        private readonly Label stateLabel;
        private readonly Label feedbackLabel;
        private readonly Button viewButton;
        private readonly Button startButton;
        private readonly Button stopButton;
        private readonly Timer refreshTimer;
        private readonly TrackBar cpuTrack;
        private readonly TrackBar memoryTrack;
        private readonly TrackBar storageTrack;
        private readonly TrackBar gpuTrack;
        private readonly NumericUpDown cpuNumeric;
        private readonly NumericUpDown memoryNumeric;
        private readonly NumericUpDown storageNumeric;
        private readonly NumericUpDown gpuNumeric;
        private readonly Label cpuDetail;
        private readonly Label hostInfoLabel;
        private readonly Label resourceFeedbackLabel;
        private readonly Button saveButton;
        private bool busy;
        private bool checking;
        private bool resourceBusy;
        private bool changingResources;
        private int hostLogicalProcessors;

        [DllImport("user32.dll")]
        private static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr hWnd);

        public MainForm(string controllerConfigPath)
        {
            Dictionary<string, object> controller = ReadControllerConfig(controllerConfigPath);
            vmName = GetString(controller, "VmName", "MuseWindowsVM");
            configPath = GetString(controller, "ConfigPath", Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "MuseWindowsVM", "config.local.ps1"));
            resourceScriptPath = GetString(controller, "ResourceScriptPath", Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "MuseWindowsVM", "scripts", "Configure-Resources.ps1"));

            Text = vmName + " 控制面板";
            Font = new Font("Microsoft YaHei UI", 10F, FontStyle.Regular, GraphicsUnit.Point);
            BackColor = Color.White;
            ClientSize = new Size(450, 650);
            FormBorderStyle = FormBorderStyle.FixedSingle;
            MaximizeBox = false;
            MinimizeBox = true;
            StartPosition = FormStartPosition.CenterScreen;

            Label title = new Label();
            title.Text = vmName + " 控制面板";
            title.Font = new Font("Microsoft YaHei UI", 14F, FontStyle.Bold, GraphicsUnit.Point);
            title.ForeColor = Color.FromArgb(32, 38, 46);
            title.AutoSize = true;
            title.Location = new Point(22, 18);
            Controls.Add(title);

            stateLabel = new Label();
            stateLabel.Text = "状态：正在读取…";
            stateLabel.Font = new Font("Microsoft YaHei UI", 10F, FontStyle.Regular, GraphicsUnit.Point);
            stateLabel.ForeColor = Color.DimGray;
            stateLabel.AutoSize = true;
            stateLabel.Location = new Point(25, 57);
            Controls.Add(stateLabel);

            viewButton = MakeButton("看屏幕", 24, 98, Color.FromArgb(48, 120, 210), 122, 48);
            startButton = MakeButton("开机", 164, 98, Color.FromArgb(28, 145, 93), 122, 48);
            stopButton = MakeButton("关机", 304, 98, Color.FromArgb(200, 75, 70), 122, 48);
            viewButton.Click += delegate { OpenScreen(); };
            startButton.Click += delegate { StartPowerOperation(true); };
            stopButton.Click += delegate { StartPowerOperation(false); };
            Controls.Add(viewButton);
            Controls.Add(startButton);
            Controls.Add(stopButton);

            feedbackLabel = new Label();
            feedbackLabel.Text = "关机为正常关机，不会强制断电。\n关闭控制面板或屏幕窗口都不会关闭虚拟机。";
            feedbackLabel.ForeColor = Color.FromArgb(90, 98, 108);
            feedbackLabel.Location = new Point(24, 166);
            feedbackLabel.Size = new Size(405, 52);
            Controls.Add(feedbackLabel);

            GroupBox resourceGroup = new GroupBox();
            resourceGroup.Text = "资源分配（开机时生效）";
            resourceGroup.Location = new Point(20, 225);
            resourceGroup.Size = new Size(410, 340);
            resourceGroup.ForeColor = Color.FromArgb(55, 63, 72);
            Controls.Add(resourceGroup);

            cpuTrack = new TrackBar();
            cpuNumeric = new NumericUpDown();
            memoryTrack = new TrackBar();
            memoryNumeric = new NumericUpDown();
            storageTrack = new TrackBar();
            storageNumeric = new NumericUpDown();
            gpuTrack = new TrackBar();
            gpuNumeric = new NumericUpDown();
            MakeResourceRow(resourceGroup, "CPU", 30, 1, 100, 50, "%", cpuTrack, cpuNumeric);
            MakeResourceRow(resourceGroup, "内存", 90, 4, 28, 16, "GB", memoryTrack, memoryNumeric);
            MakeResourceRow(resourceGroup, "存储", 150, 64, 4096, 80, "GB", storageTrack, storageNumeric);
            MakeResourceRow(resourceGroup, "显卡", 210, 0, 100, 60, "%", gpuTrack, gpuNumeric);
            cpuTrack.TickFrequency = 5;
            memoryTrack.TickFrequency = 2;
            storageTrack.TickFrequency = 256;
            gpuTrack.TickFrequency = 10;

            cpuDetail = new Label();
            cpuDetail.Location = new Point(96, 58);
            cpuDetail.Size = new Size(285, 24);
            cpuDetail.ForeColor = Color.DimGray;
            cpuDetail.Font = new Font("Microsoft YaHei UI", 8.5F);
            resourceGroup.Controls.Add(cpuDetail);

            saveButton = MakeButton("保存资源设置", 18, 263, Color.FromArgb(48, 120, 210), 374, 38);
            saveButton.Click += delegate { SaveResources(); };
            resourceGroup.Controls.Add(saveButton);

            resourceFeedbackLabel = new Label();
            resourceFeedbackLabel.Text = "正在读取当前配置…";
            resourceFeedbackLabel.Location = new Point(15, 306);
            resourceFeedbackLabel.Size = new Size(380, 28);
            resourceFeedbackLabel.ForeColor = Color.DimGray;
            resourceFeedbackLabel.Font = new Font("Microsoft YaHei UI", 8.5F);
            resourceGroup.Controls.Add(resourceFeedbackLabel);

            Label resourceNote = new Label();
            resourceNote.Text = "运行中保存会在下次开机前应用；存储只能安全扩容。\nCPU、内存、GPU 随正常关机释放，存储和数据保留。";
            resourceNote.Location = new Point(24, 575);
            resourceNote.Size = new Size(405, 44);
            resourceNote.ForeColor = Color.FromArgb(90, 98, 108);
            resourceNote.Font = new Font("Microsoft YaHei UI", 8.5F);
            Controls.Add(resourceNote);

            hostInfoLabel = new Label();
            hostInfoLabel.Text = "正在读取主机硬件…";
            hostInfoLabel.Location = new Point(24, 621);
            hostInfoLabel.Size = new Size(405, 24);
            hostInfoLabel.ForeColor = Color.DimGray;
            hostInfoLabel.Font = new Font("Microsoft YaHei UI", 8F);
            hostInfoLabel.AutoEllipsis = true;
            Controls.Add(hostInfoLabel);

            cpuTrack.ValueChanged += delegate { TrackToNumeric(cpuTrack, cpuNumeric, true); };
            memoryTrack.ValueChanged += delegate { TrackToNumeric(memoryTrack, memoryNumeric, false); };
            storageTrack.ValueChanged += delegate { TrackToNumeric(storageTrack, storageNumeric, false); };
            gpuTrack.ValueChanged += delegate { TrackToNumeric(gpuTrack, gpuNumeric, false); };
            cpuNumeric.ValueChanged += delegate { NumericToTrack(cpuNumeric, cpuTrack, true); };
            memoryNumeric.ValueChanged += delegate { NumericToTrack(memoryNumeric, memoryTrack, false); };
            storageNumeric.ValueChanged += delegate { NumericToTrack(storageNumeric, storageTrack, false); };
            gpuNumeric.ValueChanged += delegate { NumericToTrack(gpuNumeric, gpuTrack, false); };

            refreshTimer = new Timer();
            refreshTimer.Interval = 10000;
            refreshTimer.Tick += delegate { RefreshState(); };
            refreshTimer.Start();
        }

        private static Dictionary<string, object> ReadControllerConfig(string path)
        {
            try
            {
                if (string.IsNullOrWhiteSpace(path))
                    path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "MuseWindowsVM", "controller.json");
                if (File.Exists(path))
                    return new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(File.ReadAllText(path, Encoding.UTF8));
            }
            catch { }
            return new Dictionary<string, object>();
        }

        private static Button MakeButton(string text, int x, int y, Color color, int width, int height)
        {
            Button button = new Button();
            button.Text = text;
            button.Location = new Point(x, y);
            button.Size = new Size(width, height);
            button.FlatStyle = FlatStyle.Flat;
            button.FlatAppearance.BorderSize = 0;
            button.BackColor = color;
            button.ForeColor = Color.White;
            button.Font = new Font("Microsoft YaHei UI", 11F, FontStyle.Bold, GraphicsUnit.Point);
            button.Cursor = Cursors.Hand;
            return button;
        }

        private static void MakeResourceRow(Control parent, string name, int y, int minimum, int maximum, int value, string unit, TrackBar track, NumericUpDown numeric)
        {
            Label label = new Label();
            label.Text = name;
            label.Location = new Point(15, y + 4);
            label.Size = new Size(72, 26);
            parent.Controls.Add(label);

            track.Location = new Point(91, y);
            track.Size = new Size(190, 32);
            track.Minimum = minimum;
            track.Maximum = maximum;
            track.Value = value;
            track.TickStyle = TickStyle.BottomRight;
            parent.Controls.Add(track);

            numeric.Location = new Point(293, y + 1);
            numeric.Size = new Size(62, 28);
            numeric.Minimum = minimum;
            numeric.Maximum = maximum;
            numeric.Value = value;
            parent.Controls.Add(numeric);

            Label unitLabel = new Label();
            unitLabel.Text = unit;
            unitLabel.Location = new Point(358, y + 5);
            unitLabel.Size = new Size(42, 24);
            parent.Controls.Add(unitLabel);
        }

        private void TrackToNumeric(TrackBar track, NumericUpDown numeric, bool updateCpu)
        {
            if (changingResources) return;
            changingResources = true;
            numeric.Value = track.Value;
            changingResources = false;
            if (updateCpu) UpdateCpuDetail();
        }

        private void NumericToTrack(NumericUpDown numeric, TrackBar track, bool updateCpu)
        {
            if (changingResources) return;
            changingResources = true;
            track.Value = (int)numeric.Value;
            changingResources = false;
            if (updateCpu) UpdateCpuDetail();
        }

        private void UpdateCpuDetail()
        {
            if (hostLogicalProcessors <= 0) return;
            int count = Math.Max(1, (int)Math.Floor(hostLogicalProcessors * (double)cpuNumeric.Value / 100.0));
            cpuDetail.Text = "约 " + count + " / " + hostLogicalProcessors + " 个逻辑处理器";
        }

        protected override void OnShown(EventArgs e)
        {
            base.OnShown(e);
            RefreshState();
            LoadResources();
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            if (busy || resourceBusy)
            {
                feedbackLabel.ForeColor = Color.FromArgb(180, 115, 20);
                feedbackLabel.Text = "正在执行操作，请等待完成后再关闭窗口。";
                e.Cancel = true;
                return;
            }
            refreshTimer.Stop();
            base.OnFormClosing(e);
        }

        private void OpenScreen()
        {
            try
            {
                foreach (Process existing in Process.GetProcessesByName("vmconnect"))
                {
                    if (existing.MainWindowHandle != IntPtr.Zero && existing.MainWindowTitle.IndexOf(vmName, StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        ShowWindowAsync(existing.MainWindowHandle, 9);
                        SetForegroundWindow(existing.MainWindowHandle);
                        feedbackLabel.ForeColor = Color.FromArgb(28, 125, 82);
                        feedbackLabel.Text = "已切换到虚拟机屏幕。";
                        return;
                    }
                }
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = @"C:\Windows\System32\vmconnect.exe";
                psi.Arguments = "localhost " + vmName;
                psi.WorkingDirectory = @"C:\Windows\System32";
                psi.UseShellExecute = true;
                Process.Start(psi);
                feedbackLabel.ForeColor = Color.FromArgb(28, 125, 82);
                feedbackLabel.Text = "已打开虚拟机屏幕。";
            }
            catch (Exception ex) { ShowError("打开屏幕失败", ex.Message); }
        }

        private void StartPowerOperation(bool starting)
        {
            if (busy || resourceBusy) return;
            if (!starting)
            {
                DialogResult consent = MessageBox.Show(this,
                    "即将正常关闭虚拟机 " + vmName + "。\r\n\r\n这不是强制断电，但会中断虚拟机内正在运行的程序。主机不会关机、重启或注销。\r\n\r\n是否继续？",
                    "确认正常关机", MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2);
                if (consent != DialogResult.Yes)
                {
                    feedbackLabel.ForeColor = Color.FromArgb(90, 98, 108);
                    feedbackLabel.Text = "已取消关机，虚拟机未做任何更改。";
                    return;
                }
            }
            busy = true;
            startButton.Enabled = false;
            stopButton.Enabled = false;
            saveButton.Enabled = false;
            stateLabel.ForeColor = Color.FromArgb(180, 115, 20);
            stateLabel.Text = starting ? "状态：正在后台开机…" : "状态：正在后台正常关机…";
            feedbackLabel.ForeColor = Color.FromArgb(90, 98, 108);
            feedbackLabel.Text = "请稍等，完成后会在这里显示结果。";
            string command = BuildResourceCommand(starting ? "Start" : "Stop", false);
            if (!starting) command += " -AcceptPowerAction";
            Task.Factory.StartNew(delegate
            {
                string result = "";
                string error = null;
                try { result = RunPowerShell(command, 120000); }
                catch (Exception ex) { error = ex.Message; }
                FinishPowerOperation(starting, result, error);
            });
        }

        private void FinishPowerOperation(bool starting, string result, string error)
        {
            if (IsDisposed || Disposing) return;
            try
            {
                BeginInvoke((MethodInvoker)delegate
                {
                    busy = false;
                    startButton.Enabled = true;
                    stopButton.Enabled = true;
                    saveButton.Enabled = true;
                    if (error != null)
                    {
                        ShowError(starting ? "开机失败" : "关机失败", error);
                        RefreshState();
                        return;
                    }
                    SetState(starting ? "Running" : "Off");
                    feedbackLabel.ForeColor = Color.FromArgb(28, 125, 82);
                    feedbackLabel.Text = GetMessage(result, starting ? "开机完成，虚拟机正在运行。" : "正常关机完成，内存和 GPU 分区已释放。");
                    if (!starting)
                    {
                        Dictionary<string, object> data = ParseJson(result);
                        if (data.Count > 0 && (!GetBool(data, "MemoryReleased", true) || !GetBool(data, "GpuReleased", true)))
                            feedbackLabel.ForeColor = Color.FromArgb(180, 115, 20);
                    }
                });
            }
            catch (ObjectDisposedException) { }
            catch (InvalidOperationException) { }
        }

        private void RefreshState()
        {
            if (busy || checking || resourceBusy || IsDisposed || Disposing) return;
            checking = true;
            Task.Factory.StartNew(delegate
            {
                string result = "";
                string error = null;
                try { result = RunPowerShell("(Get-VM -Name '" + EscapePs(vmName) + "' -ErrorAction Stop).State.ToString()", 20000); }
                catch (Exception ex) { error = ex.Message; }
                if (IsDisposed || Disposing) return;
                try
                {
                    BeginInvoke((MethodInvoker)delegate
                    {
                        checking = false;
                        if (busy) return;
                        if (error != null)
                        {
                            stateLabel.ForeColor = Color.Firebrick;
                            stateLabel.Text = "状态：读取失败";
                        }
                        else SetState(result);
                    });
                }
                catch (ObjectDisposedException) { checking = false; }
                catch (InvalidOperationException) { checking = false; }
            });
        }

        private void LoadResources()
        {
            resourceBusy = true;
            saveButton.Enabled = false;
            Task.Factory.StartNew(delegate
            {
                string result = "";
                string error = null;
                try { result = RunPowerShell(BuildResourceCommand("Get", false), 45000); }
                catch (Exception ex) { error = ex.Message; }
                if (IsDisposed || Disposing) return;
                try
                {
                    BeginInvoke((MethodInvoker)delegate
                    {
                        resourceBusy = false;
                        saveButton.Enabled = true;
                        if (error != null)
                        {
                            resourceFeedbackLabel.ForeColor = Color.Firebrick;
                            resourceFeedbackLabel.Text = "资源读取失败：" + Short(error, 80);
                            return;
                        }
                        PopulateResources(result);
                    });
                }
                catch (ObjectDisposedException) { }
                catch (InvalidOperationException) { }
            });
        }

        private void PopulateResources(string json)
        {
            Dictionary<string, object> data = ParseJson(json);
            hostLogicalProcessors = GetInt(data, "HostLogicalProcessors", Environment.ProcessorCount);
            changingResources = true;
            int maximumMemory = GetInt(data, "MaximumMemoryGB", 28);
            memoryTrack.Maximum = maximumMemory;
            memoryNumeric.Maximum = maximumMemory;
            SetTrackAndNumeric(cpuTrack, cpuNumeric, GetInt(data, "CpuPercent", 50));
            SetTrackAndNumeric(memoryTrack, memoryNumeric, GetInt(data, "MemoryGB", 16));
            int storage = GetInt(data, "StorageGB", 80);
            int currentStorage = GetInt(data, "CurrentStorageGB", 64);
            storageTrack.Minimum = Math.Max(64, currentStorage);
            storageNumeric.Minimum = Math.Max(64, currentStorage);
            SetTrackAndNumeric(storageTrack, storageNumeric, Math.Max(storage, currentStorage));
            SetTrackAndNumeric(gpuTrack, gpuNumeric, GetInt(data, "GpuPercent", 60));
            changingResources = false;
            UpdateCpuDetail();
            bool gpuSupported = GetBool(data, "GpuSupported", false);
            gpuTrack.Enabled = gpuSupported;
            gpuNumeric.Enabled = gpuSupported;
            hostInfoLabel.Text = "主机：" + hostLogicalProcessors + " 线程 / " + GetInt(data, "HostMemoryGB", 0) + " GB · " + GetString(data, "GpuName", "NVIDIA");
            resourceFeedbackLabel.ForeColor = Color.DimGray;
            resourceFeedbackLabel.Text = "已读取配置。存储为 " + GetString(data, "StorageType", "Dynamic") + " 动态硬盘。";
        }

        private static void SetTrackAndNumeric(TrackBar track, NumericUpDown numeric, int value)
        {
            value = Math.Max((int)numeric.Minimum, Math.Min((int)numeric.Maximum, value));
            numeric.Value = value;
            track.Value = value;
        }

        private void SaveResources()
        {
            if (busy || resourceBusy) return;
            resourceBusy = true;
            saveButton.Enabled = false;
            startButton.Enabled = false;
            stopButton.Enabled = false;
            resourceFeedbackLabel.ForeColor = Color.FromArgb(180, 115, 20);
            resourceFeedbackLabel.Text = "正在后台保存并检查配置…";
            string command = BuildResourceCommand("Save", true);
            Task.Factory.StartNew(delegate
            {
                string result = "";
                string error = null;
                try { result = RunPowerShell(command, 120000); }
                catch (Exception ex) { error = ex.Message; }
                if (IsDisposed || Disposing) return;
                try
                {
                    BeginInvoke((MethodInvoker)delegate
                    {
                        resourceBusy = false;
                        saveButton.Enabled = true;
                        startButton.Enabled = true;
                        stopButton.Enabled = true;
                        if (error != null)
                        {
                            resourceFeedbackLabel.ForeColor = Color.Firebrick;
                            resourceFeedbackLabel.Text = "保存失败：" + Short(error, 90);
                            return;
                        }
                        Dictionary<string, object> data = ParseJson(result);
                        resourceFeedbackLabel.ForeColor = Color.FromArgb(28, 125, 82);
                        string message = GetMessage(result, "资源设置已保存。");
                        if (GetBool(data, "StorageExpanded", false)) message += " C 盘将在下次开机时扩展。";
                        resourceFeedbackLabel.Text = message;
                    });
                }
                catch (ObjectDisposedException) { }
                catch (InvalidOperationException) { }
            });
        }

        private string BuildResourceCommand(string action, bool includeValues)
        {
            string command = "[Console]::OutputEncoding=[Text.Encoding]::UTF8; & '" + EscapePs(resourceScriptPath) + "' -Action " + action + " -ConfigPath '" + EscapePs(configPath) + "'";
            if (includeValues)
            {
                command += " -CpuPercent " + (int)cpuNumeric.Value + " -CpuCount 0";
                command += " -MemoryGB " + (int)memoryNumeric.Value;
                command += " -StorageGB " + (int)storageNumeric.Value;
                command += " -GpuPercent " + (int)gpuNumeric.Value;
            }
            return command;
        }

        private void SetState(string state)
        {
            state = (state ?? "").Trim();
            if (state.Equals("Running", StringComparison.OrdinalIgnoreCase))
            {
                stateLabel.ForeColor = Color.FromArgb(28, 145, 93);
                stateLabel.Text = "状态：正在运行";
            }
            else if (state.Equals("Off", StringComparison.OrdinalIgnoreCase))
            {
                stateLabel.ForeColor = Color.DimGray;
                stateLabel.Text = "状态：已关机";
            }
            else
            {
                stateLabel.ForeColor = Color.FromArgb(180, 115, 20);
                stateLabel.Text = "状态：" + state;
            }
        }

        private void ShowError(string title, string message)
        {
            stateLabel.ForeColor = Color.Firebrick;
            stateLabel.Text = "状态：操作未完成";
            feedbackLabel.ForeColor = Color.Firebrick;
            feedbackLabel.Text = title + "：" + Short(message, 260);
        }

        private static string Short(string value, int length)
        {
            string clean = (value ?? "未知错误").Trim();
            return clean.Length > length ? clean.Substring(0, length) + "…" : clean;
        }

        private static string EscapePs(string value) { return (value ?? "").Replace("'", "''"); }

        private static Dictionary<string, object> ParseJson(string json)
        {
            try { return new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(json); }
            catch { return new Dictionary<string, object>(); }
        }

        private static string GetMessage(string json, string fallback)
        {
            return GetString(ParseJson(json), "Message", fallback);
        }

        private static string GetString(Dictionary<string, object> data, string key, string fallback)
        {
            object value;
            return data.TryGetValue(key, out value) && value != null ? Convert.ToString(value) : fallback;
        }

        private static int GetInt(Dictionary<string, object> data, string key, int fallback)
        {
            object value;
            try { return data.TryGetValue(key, out value) && value != null ? Convert.ToInt32(value) : fallback; }
            catch { return fallback; }
        }

        private static bool GetBool(Dictionary<string, object> data, string key, bool fallback)
        {
            object value;
            try { return data.TryGetValue(key, out value) && value != null ? Convert.ToBoolean(value) : fallback; }
            catch { return fallback; }
        }

        private static void KillProcessTree(Process process)
        {
            try
            {
                ProcessStartInfo kill = new ProcessStartInfo();
                kill.FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "taskkill.exe");
                kill.Arguments = "/PID " + process.Id + " /T /F";
                kill.UseShellExecute = false;
                kill.CreateNoWindow = true;
                kill.WindowStyle = ProcessWindowStyle.Hidden;
                using (Process killer = Process.Start(kill)) killer.WaitForExit(10000);
            }
            catch { }
            try { if (!process.HasExited) process.Kill(); } catch { }
        }

        private static string RunPowerShell(string command, int timeoutMs)
        {
            string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(command));
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = PowerShellPath;
            psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.StandardOutputEncoding = Encoding.UTF8;
            psi.StandardErrorEncoding = Encoding.UTF8;
            using (Process process = Process.Start(psi))
            {
                Task<string> outputTask = process.StandardOutput.ReadToEndAsync();
                Task<string> errorTask = process.StandardError.ReadToEndAsync();
                if (!process.WaitForExit(timeoutMs))
                {
                    KillProcessTree(process);
                    try { process.WaitForExit(5000); } catch { }
                    throw new TimeoutException("后台操作超过 " + (timeoutMs / 1000) + " 秒，已结束本次 PowerShell 进程树；未执行强制关机，请检查状态后重试。");
                }
                Task.WaitAll(new Task[] { outputTask, errorTask }, 5000);
                string output = outputTask.Status == TaskStatus.RanToCompletion ? outputTask.Result : "";
                string errors = errorTask.Status == TaskStatus.RanToCompletion ? errorTask.Result : "";
                if (process.ExitCode != 0)
                    throw new InvalidOperationException(string.IsNullOrWhiteSpace(errors) ? output : errors);
                return output.Trim();
            }
        }
    }
}
