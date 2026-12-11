# Windows account lookup distinguishes users from groups and aliases.
if ($null -eq ('Clc.Host.Account' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;

namespace Clc.Host {
    public static class Account {
        [DllImport("advapi32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
        private static extern bool LookupAccountNameW(string system, string account, [Out] byte[] sid, ref uint sidLength,
            StringBuilder domain, ref uint domainLength, out int use);

        public static string ResolveUserSid(string account) {
            uint sidLength=0, domainLength=0;
            if (LookupAccountNameW(null,account,null,ref sidLength,null,ref domainLength,out _) ||
                Marshal.GetLastWin32Error()!=122) throw new Win32Exception();
            var sid=new byte[sidLength];
            if (!LookupAccountNameW(null,account,sid,ref sidLength,new StringBuilder((int)domainLength),ref domainLength,out int use))
                throw new Win32Exception();
            if (use!=1) throw new ArgumentException("A Windows user account is required.");
            return new SecurityIdentifier(sid,0).Value;
        }
    }
}
'@
}
