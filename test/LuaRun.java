import li.cil.repack.com.naef.jnlua.*;
import java.io.*;
import java.nio.file.*;
// Runs a Lua file under OC's own JNLua natives (Lua 5.2 or 5.3), with a small `host` table for file access.
public class LuaRun {
  static String s(LuaState L, int i) { return new String(L.toByteArray(i), java.nio.charset.StandardCharsets.UTF_8); }
  static void fn(LuaState L, String name, JavaFunction f) { L.pushJavaFunction(f); L.setField(-2, name); }
  public static void main(String[] a) throws Exception {
    String ver = a[0];
    String dir = new File(LuaRun.class.getProtectionDomain().getCodeSource().getLocation().toURI()).getPath();
    System.load(new File(dir, "libjnlua" + ver + "-windows-x86_64.dll").getAbsolutePath());
    LuaState L = ver.equals("53") ? new LuaStateFiveThree() : new LuaState();
    for (LuaState.Library lib : LuaState.Library.values()) {
      if (lib.name().equals("JAVA")) continue;
      try { L.openLib(lib); L.pop(1); } catch (Exception e) { }
    }
    L.newTable();
    for (int i = 2; i < a.length; i++) { L.pushString(a[i]); L.rawSet(-2, i - 1); }
    L.setGlobal("arg");
    L.newTable();
    fn(L, "read", st -> { try { st.pushByteArray(Files.readAllBytes(Paths.get(s(st, 1)))); } catch (IOException e) { st.pushNil(); } return 1; });
    fn(L, "write", st -> { try { Path p = Paths.get(s(st, 1)); if (p.getParent() != null) Files.createDirectories(p.getParent()); Files.write(p, st.toByteArray(2)); st.pushBoolean(true); } catch (IOException e) { st.pushNil(); } return 1; });
    fn(L, "append", st -> { try { Files.write(Paths.get(s(st, 1)), st.toByteArray(2), StandardOpenOption.CREATE, StandardOpenOption.APPEND); st.pushBoolean(true); } catch (IOException e) { st.pushNil(); } return 1; });
    fn(L, "exists", st -> { st.pushBoolean(Files.exists(Paths.get(s(st, 1)))); return 1; });
    fn(L, "isdir", st -> { st.pushBoolean(Files.isDirectory(Paths.get(s(st, 1)))); return 1; });
    fn(L, "size", st -> { try { st.pushNumber(Files.size(Paths.get(s(st, 1)))); } catch (IOException e) { st.pushNumber(0); } return 1; });
    fn(L, "mkdir", st -> { try { Files.createDirectories(Paths.get(s(st, 1))); st.pushBoolean(true); } catch (IOException e) { st.pushBoolean(false); } return 1; });
    fn(L, "remove", st -> { try { st.pushBoolean(Files.deleteIfExists(Paths.get(s(st, 1)))); } catch (IOException e) { st.pushBoolean(false); } return 1; });
    fn(L, "rename", st -> { try { Files.move(Paths.get(s(st, 1)), Paths.get(s(st, 2)), StandardCopyOption.REPLACE_EXISTING); st.pushBoolean(true); } catch (IOException e) { st.pushBoolean(false); } return 1; });
    fn(L, "list", st -> { st.newTable(); File[] fs = new File(s(st, 1)).listFiles(); int i = 1; if (fs != null) { java.util.Arrays.sort(fs); for (File f : fs) { st.pushString(f.getName() + (f.isDirectory() ? "/" : "")); st.rawSet(-2, i++); } } return 1; });
    fn(L, "time", st -> { st.pushNumber(System.nanoTime() / 1e9); return 1; });
    fn(L, "out", st -> { System.out.print(s(st, 1)); System.out.flush(); return 0; });
    // real crypto for the simulated data card (the same Java classes OpenComputers uses)
    fn(L, "sha256", st -> { try { st.pushByteArray(java.security.MessageDigest.getInstance("SHA-256").digest(st.toByteArray(1))); } catch (Exception e) { st.pushNil(); } return 1; });
    fn(L, "ecdsaVerify", st -> {
      try {
        java.security.PublicKey k = java.security.KeyFactory.getInstance("EC").generatePublic(new java.security.spec.X509EncodedKeySpec(st.toByteArray(2)));
        java.security.Signature sg = java.security.Signature.getInstance("SHA256withECDSA");
        sg.initVerify(k); sg.update(st.toByteArray(1));
        st.pushBoolean(sg.verify(st.toByteArray(3)));
      } catch (Exception e) { st.pushBoolean(false); }
      return 1;
    });
    L.setGlobal("host");
    byte[] src = Files.readAllBytes(Paths.get(a[1]));
    int code = 0;
    try {
      L.load(new ByteArrayInputStream(src), "=" + a[1], "t");
      L.call(0, 0);
    } catch (LuaException e) {
      System.out.flush();
      System.err.println("LUA ERROR: " + e.getMessage());
      code = 1;
    }
    System.out.flush();
    L.close();
    System.exit(code);
  }
}
