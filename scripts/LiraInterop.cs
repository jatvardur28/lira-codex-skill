using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

public sealed class LiraInterop : ITypeLibImporterNotifySink
{
    [DllImport("oleaut32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    private static extern void LoadTypeLibEx(string path, int regKind, out ITypeLib library);

    public Assembly ResolveRef(object typeLibrary)
    {
        throw new NotSupportedException("This library requires an additional COM reference.");
    }
    public void ReportEvent(ImporterEventKind kind, int code, string message)
    {
        if (kind == ImporterEventKind.ERROR_REFTOINVALIDTYPELIB)
            throw new InvalidDataException(message);
    }
    public static void Build(string source, string destination, string managedNamespace)
    {
        if (File.Exists(destination)) throw new IOException("Interop output already exists.");
        ITypeLib library;
        LoadTypeLibEx(source, 2, out library); // REGKIND_NONE
        try {
            var builder = new TypeLibConverter().ConvertTypeLibToAssembly(library, destination, 0,
                new LiraInterop(), null, null, managedNamespace, null);
            builder.Save(Path.GetFileName(destination));
        } finally { Marshal.ReleaseComObject(library); }
    }
}
