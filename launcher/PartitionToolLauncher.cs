using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;
using System.Windows.Forms;

[assembly: AssemblyTitle("파티션 도구")]
[assembly: AssemblyProduct("파티션 도구")]
[assembly: AssemblyDescription("Windows C: 드라이브와 복구 파티션 관리")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]

internal static class PartitionToolLauncher
{
    private const string WorkerCommand =
        "$bytes = [Convert]::FromBase64String([Console]::In.ReadToEnd()); " +
        "$scriptText = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF); " +
        "& ([ScriptBlock]::Create($scriptText))";

    [STAThread]
    private static int Main()
    {
        try
        {
            string payload = ReadEmbeddedScript();
            string windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            string powershell = Path.Combine(windows, @"System32\WindowsPowerShell\v1.0\powershell.exe");
            string command = Convert.ToBase64String(Encoding.Unicode.GetBytes(WorkerCommand));
            var start = new ProcessStartInfo(powershell,
                "-NoLogo -NoProfile -STA -NonInteractive -EncodedCommand " + command)
            {
                WorkingDirectory = Path.Combine(windows, "System32"),
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardInput = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };

            using (var worker = new Process { StartInfo = start })
            {
                if (!worker.Start()) throw new InvalidOperationException("Windows PowerShell을 실행할 수 없습니다.");
                var output = worker.StandardOutput.ReadToEndAsync();
                var errors = worker.StandardError.ReadToEndAsync();
                worker.StandardInput.Write(payload);
                worker.StandardInput.Close();
                worker.WaitForExit();
                output.GetAwaiter().GetResult();
                string error = errors.GetAwaiter().GetResult();
                if (worker.ExitCode != 0)
                {
                    string details = error.Trim();
                    if (details.Length > 1800) details = details.Substring(0, 1800);
                    if (details.Length == 0) details = "Windows PowerShell 종료 코드 " + worker.ExitCode;
                    throw new InvalidOperationException(details);
                }
            }

            return 0;
        }
        catch (Exception exception)
        {
            MessageBox.Show("프로그램을 시작하지 못했습니다.\r\n\r\n" + exception.Message,
                "파티션 도구", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    private static string ReadEmbeddedScript()
    {
        using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("PartitionTool.ps1"))
        using (var bytes = new MemoryStream())
        {
            if (stream == null) throw new InvalidOperationException("파티션 도구 리소스를 찾을 수 없습니다.");
            stream.CopyTo(bytes);
            return Convert.ToBase64String(bytes.ToArray());
        }
    }
}
