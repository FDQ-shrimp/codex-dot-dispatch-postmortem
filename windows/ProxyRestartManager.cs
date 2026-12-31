using System;
using System.Runtime.InteropServices;
using System.Text;
public static class ProxyRestartManager {
    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessIdentity { public uint Pid, StartLow, StartHigh; }
    [DllImport("rstrtmgr.dll", CharSet=CharSet.Unicode)]
    private static extern uint RmStartSession(out uint session, uint flags, StringBuilder key);
    [DllImport("rstrtmgr.dll", CharSet=CharSet.Unicode)]
    private static extern uint RmRegisterResources(uint session, uint fileCount, IntPtr fileNames,
        uint appCount, [In] ProcessIdentity[] apps, uint svcCount, IntPtr services);
    [DllImport("rstrtmgr.dll")]
    private static extern uint RmShutdown(uint session, uint flags, IntPtr progress);
    [DllImport("rstrtmgr.dll")]
    private static extern uint RmEndSession(uint session);
    public static uint RequestGracefulExit(int pid, long fileTime) {
        uint session;
        uint status = RmStartSession(out session, 0, new StringBuilder(33));
        if (status != 0) return status;
        try {
            var target = new ProcessIdentity { Pid = (uint)pid,
                StartLow = unchecked((uint)fileTime), StartHigh = (uint)(fileTime >> 32) };
            status = RmRegisterResources(session, 0, IntPtr.Zero, 1, new[]{target}, 0, IntPtr.Zero);
            return status == 0 ? RmShutdown(session, 0, IntPtr.Zero) : status;
        } finally { RmEndSession(session); }
    }
}
