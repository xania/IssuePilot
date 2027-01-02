# Create an owned process-tree boundary: no model runs until the wrapper is
# assigned. Its handle deliberately remains open until wrapper process exit.
if($IsWindows -and !('IssuePilotModelJob' -as [type])){
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.ComponentModel;
public static class IssuePilotModelJob {
 [StructLayout(LayoutKind.Sequential)] struct Basic {
  public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
  public uint LimitFlags;
  public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
  public uint ActiveProcessLimit;
  public UIntPtr Affinity;
  public uint PriorityClass, SchedulingClass;
 }
 [StructLayout(LayoutKind.Sequential)] struct Io {
  public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount,
      ReadTransferCount, WriteTransferCount, OtherTransferCount;
 }
 [StructLayout(LayoutKind.Sequential)] struct Extended {
  public Basic BasicLimitInformation; public Io IoInfo;
  public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
 }
 [StructLayout(LayoutKind.Sequential)] struct Accounting {
  public long TotalUserTime, TotalKernelTime, ThisPeriodTotalUserTime, ThisPeriodTotalKernelTime;
  public uint TotalPageFaultCount, TotalProcesses, ActiveProcesses, TotalTerminatedProcesses;
 }
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr CreateJobObject(IntPtr attrs,string name);
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr OpenJobObject(uint access,bool inherit,string name);
 [DllImport("kernel32.dll",SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job,int kind,ref Extended info,uint size);
 [DllImport("kernel32.dll",SetLastError=true)] static extern bool QueryInformationJobObject(IntPtr job,int kind,out Accounting info,uint size,IntPtr ret);
 [DllImport("kernel32.dll",SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job,IntPtr process);
 [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
 [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
 public static void Contain(string name) {
  IntPtr h=CreateJobObject(IntPtr.Zero,name); int err=Marshal.GetLastWin32Error();
  if(h==IntPtr.Zero) throw new Win32Exception(err);
  if(err==183){CloseHandle(h);throw new InvalidOperationException("Model job name already exists");}
  Extended e=new Extended();e.BasicLimitInformation.LimitFlags=0x2000;
  if(!SetInformationJobObject(h,9,ref e,(uint)Marshal.SizeOf(e)) || !AssignProcessToJobObject(h,GetCurrentProcess())){
   err=Marshal.GetLastWin32Error();CloseHandle(h);throw new Win32Exception(err);
  }
  // Do not close: the kernel closes this handle on wrapper process death
  // and terminates all descendants before the job can disappear.
 }
 public static bool Gone(string name) {
  IntPtr h=OpenJobObject(4,false,name);
  if(h==IntPtr.Zero) return Marshal.GetLastWin32Error()==2;
  try{
   Accounting a;
   return QueryInformationJobObject(h,1,out a,(uint)Marshal.SizeOf(typeof(Accounting)),IntPtr.Zero) && a.ActiveProcesses==0;
  } finally{CloseHandle(h);}
 }
}
"@
}
# Durable capacity receipts protect model execution when the worker dies.
function Enter-ModelLeaseLock([string]$Path) {
    try { return [IO.File]::Open("$Path.lock",'OpenOrCreate','ReadWrite','None') }
    catch [IO.IOException] {
        if (($_.Exception.HResult -band 0xffff) -notin 11,32,33) {throw}
    }
}
function Write-ModelLease([string]$Path,$Record) {
    $tmp="$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($tmp,($Record|ConvertTo-Json -Depth 5 -Compress),[Text.UTF8Encoding]::new($false))
        [IO.File]::Move($tmp,$Path,$true)
    }finally {if(Test-Path -LiteralPath $tmp){Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue}}
}
function Read-ModelLease([string]$Path) {
    if(Test-Path -LiteralPath $Path){return (Get-Content -LiteralPath $Path -Raw|ConvertFrom-Json -ErrorAction Stop)}
}
function Get-ModelProcessIdentity($Process) {
    return @{pid=$Process.Id;started=$Process.StartTime.ToUniversalTime().Ticks}
}
function Test-ModelProcessGone($Identity) {
    if(!$Identity -or !$Identity.pid -or !$Identity.started){return $false}
    try{
        $proc=[Diagnostics.Process]::GetProcessById([int]$Identity.pid)
        try{return $proc.HasExited -or $proc.StartTime.ToUniversalTime().Ticks -ne [long]$Identity.started}
        finally{$proc.Dispose()}
    }catch [ArgumentException]{return $true}catch{return $false}
}
function Test-ModelLeaseActive([string]$Path) {
    try {
        $r=Read-ModelLease $Path
        if(!$r){return $false}
        if($r.nonce -cnotmatch '^[a-f0-9]{32}$' -or !$r.issue -or $r.provider -notin 'Codex','Ollama' -or $r.machine -cne [Environment]::MachineName){return $true}
        # Reserved (no wrapper checked in) can be revoked under launch lock;
        # the wrapper won't start unless it still owns this nonce.
        if($r.state -ceq 'reserved'){return $false}
        if($r.state -ceq 'terminal' -or $r.state -ceq 'contained'){
            if($IsWindows -and $r.job -ceq "Global\IssuePilotModel-$($r.nonce)"){
                return !((Test-ModelProcessGone $r.wrapper) -and [IssuePilotModelJob]::Gone($r.job))
            }
            # Non-Windows terminal receipt proves the native invocation
            # returned; an interrupted process without containment is uncertain.
            return $r.state -cne 'terminal' -or !(Test-ModelProcessGone $r.wrapper)
        }
        if($r.state -ceq 'active'){
            return !( (Test-ModelProcessGone $r.wrapper) -and (Test-ModelProcessGone $r.child) )
        }
        # 'launching' cannot rule out a child started just before receipt save.
        return $true
    }catch{return $true}
}
function Test-ModelLeaseBlocked([string]$Directory,[string]$Issue,[switch]$Local,[string]$Except='') {
    foreach($slot in 1..5){
        $path=Join-Path $Directory "ai-agent-$slot.lease.json"
        if($path -ceq $Except -or !(Test-Path -LiteralPath $path)){continue}
        try {
            $r=Read-ModelLease $path
            if(!$r -or !$r.issue -or $r.provider -notin 'Codex','Ollama'){return $true}
            if(!(($Issue -and $r.issue -ceq $Issue) -or ($Local -and $r.provider -ceq 'Ollama'))){continue}
            # Revoke only an abandoned reservation; holding its slot and
            # launch guard fences a wrapper that has not yet checked in.
            if($r.state -ceq 'reserved'){
                try{$owner=[IO.File]::Open((Join-Path $Directory "ai-agent-$slot.lock"),'OpenOrCreate','ReadWrite','None')}
                catch [IO.IOException]{return $true}
                try {
                    $guard=Enter-ModelLeaseLock $path
                    if(!$guard){return $true}
                    try{
                        $r=Read-ModelLease $path
                        if($r -and $r.state -ceq 'reserved'){Remove-Item -LiteralPath $path -ErrorAction Stop;continue}
                        if(Test-ModelLeaseActive $path){return $true}
                    }finally{$guard.Dispose()}
                }finally{$owner.Dispose()}
            }elseif(Test-ModelLeaseActive $path){return $true}
        }catch{return $true}
    }
    return $false
}
function New-ModelLease($Slot,[string]$Issue,[string]$Provider) {
    if(!$Slot -or $Slot.Name -notmatch 'ai-agent-[1-5]\.lock$'){throw 'AI model launch requires a held shared slot.'}
    $path=[IO.Path]::ChangeExtension($Slot.Name,'lease.json')
    $guard=Enter-ModelLeaseLock $path
    if(!$guard){throw 'AI model launch lease busy.'}
    try {
        if(Test-ModelLeaseActive $path){throw 'Previous model process liveness not resolved.'}
        $nonce=[guid]::NewGuid().ToString('N')
        $record=[ordered]@{nonce=$nonce;issue=$Issue;provider=$Provider;machine=[Environment]::MachineName;state='reserved';wrapper=$null;child=$null;job=''}
        Write-ModelLease $path $record
        return @{path=$path;nonce=$nonce}
    }finally{$guard.Dispose()}
}
