// OrclSSDFlash.exe: hosts the PowerShell/WPF app in-process.
// The GUI script and engine module are embedded as resources and executed straight from
// memory. Nothing is written to disk, so no other process can swap the code that runs elevated.
using System;
using System.IO;
using System.Linq;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Security.Principal;
using System.Text;
using System.Windows.Forms;

[assembly: AssemblyTitle("OrclSSDFlash")]
[assembly: AssemblyDescription("Install a Surface Laptop recovery image directly onto an NVMe SSD")]
[assembly: AssemblyProduct("OrclSSDFlash")]
[assembly: AssemblyCopyright("OrclSSDFlash")]
[assembly: AssemblyVersion("2.0.0.0")]
[assembly: AssemblyFileVersion("2.0.0.0")]

namespace OrclSSDFlash
{
    internal static class Program
    {
        [STAThread]
        private static int Main(string[] args)
        {
            int code;
            try
            {
                if (!IsAdmin())
                {
                    Fail("OrclSSDFlash must run as administrator. Right-click it and choose 'Run as administrator'.");
                    code = 1;
                }
                else
                {
                    code = RunScript(ReadResource("OrclSSDFlash.ps1"), ReadEngine(), args);
                }
            }
            catch (Exception ex)
            {
                Fail("OrclSSDFlash could not start:\n\n" + ex.Message);
                code = 1;
            }
            // Do not let leftover background runspaces keep the process alive.
            Environment.Exit(code);
            return code;
        }

        private static bool IsAdmin()
        {
            using (WindowsIdentity id = WindowsIdentity.GetCurrent())
            {
                return new WindowsPrincipal(id).IsInRole(WindowsBuiltInRole.Administrator);
            }
        }

        private static string ReadEngine()
        {
            string engine = ReadResource("FlashEngine.psm1");
            var extensions = Assembly.GetExecutingAssembly().GetManifestResourceNames()
                .Where(name => name.StartsWith("Engine.", StringComparison.Ordinal))
                .OrderBy(name => name, StringComparer.OrdinalIgnoreCase);
            int start = engine.IndexOf("# BEGIN ENGINE EXTENSIONS", StringComparison.Ordinal);
            int end = engine.IndexOf("# END ENGINE EXTENSIONS", StringComparison.Ordinal);
            return engine.Substring(0, start) + string.Join("\n", extensions.Select(ReadResource)) + "\n" + engine.Substring(end);
        }

        private static string ReadResource(string name)
        {
            using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream(name))
            {
                if (s == null) throw new InvalidOperationException("Missing embedded resource " + name);
                using (StreamReader r = new StreamReader(s, Encoding.UTF8))
                {
                    return r.ReadToEnd();
                }
            }
        }

        private static int RunScript(string scriptText, string moduleText, string[] args)
        {
            // Process-scope policy; also covers the worker runspaces the app creates.
            Environment.SetEnvironmentVariable("PSExecutionPolicyPreference", "Bypass");

            InitialSessionState iss = InitialSessionState.CreateDefault();
            using (Runspace rs = RunspaceFactory.CreateRunspace(iss))
            {
                rs.ApartmentState = System.Threading.ApartmentState.STA;
                rs.ThreadOptions = PSThreadOptions.UseCurrentThread;
                rs.Open();
                rs.SessionStateProxy.SetVariable("OrclModuleText", moduleText);
                rs.SessionStateProxy.SetVariable("OrclHostedByExe", true);
                rs.SessionStateProxy.SetVariable("OrclBulgarian", ReadResource("bg-BG.json"));
                using (PowerShell ps = PowerShell.Create())
                {
                    ps.Runspace = rs;
                    ps.AddScript(scriptText);
                    if (args.Length >= 2 && args[0].Equals("--render-preview", StringComparison.OrdinalIgnoreCase))
                    {
                        ps.AddParameter("RenderPreview", args[1]);
                    }
                    ps.Invoke();
                    if (ps.HadErrors && ps.Streams.Error.Count > 0)
                    {
                        StringBuilder sb = new StringBuilder();
                        foreach (ErrorRecord e in ps.Streams.Error.Take(3))
                        {
                            sb.AppendLine(e.ToString());
                            if (e.InvocationInfo != null) sb.AppendLine(e.InvocationInfo.PositionMessage);
                        }
                        Fail("OrclSSDFlash stopped because of an error:\n\n" + sb);
                        return 2;
                    }
                }
            }
            return 0;
        }

        private static void Fail(string message)
        {
            MessageBox.Show(message, "OrclSSDFlash", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }
}
