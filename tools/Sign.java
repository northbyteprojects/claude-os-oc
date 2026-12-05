import java.nio.file.*;
import java.security.*;
import java.security.spec.*;

/**
 * Signs Claude OS releases so computers with a Tier 3 Data Card can check /update downloads.
 * Uses what the OpenComputers data card verifies: EC P-256 keys, public key as X.509 DER
 * ("ec-public"), signatures SHA256withECDSA (DER). Run with the JDK's single-file launcher:
 *   java tools/Sign.java genkey .keys          writes .keys/update.key (private, PKCS#8) and
 *                                              .keys/update.pub; prints the public key in hex
 *   java tools/Sign.java sign .keys/update.key os/manifest.txt os/manifest.sig
 *   java tools/Sign.java verify .keys/update.pub os/manifest.txt os/manifest.sig
 * The private key never leaves this PC: .keys/ is git-ignored and never published.
 */
public class Sign {
  static String hex(byte[] b) {
    StringBuilder s = new StringBuilder();
    for (byte x : b) s.append(String.format("%02x", x));
    return s.toString();
  }
  static byte[] unhex(String h) {
    h = h.trim();
    byte[] b = new byte[h.length() / 2];
    for (int i = 0; i < b.length; i++) b[i] = (byte) Integer.parseInt(h.substring(2 * i, 2 * i + 2), 16);
    return b;
  }
  public static void main(String[] a) throws Exception {
    switch (a[0]) {
      case "genkey": {
        Path dir = Paths.get(a[1]);
        Files.createDirectories(dir);
        if (Files.exists(dir.resolve("update.key"))) throw new IllegalStateException("update.key exists; refusing to overwrite");
        KeyPairGenerator g = KeyPairGenerator.getInstance("EC");
        g.initialize(new ECGenParameterSpec("secp256r1"), new SecureRandom());
        KeyPair kp = g.generateKeyPair();
        Files.write(dir.resolve("update.key"), kp.getPrivate().getEncoded());
        Files.write(dir.resolve("update.pub"), kp.getPublic().getEncoded());
        System.out.println(hex(kp.getPublic().getEncoded()));
        break;
      }
      case "sign": {
        PrivateKey k = KeyFactory.getInstance("EC").generatePrivate(new PKCS8EncodedKeySpec(Files.readAllBytes(Paths.get(a[1]))));
        Signature s = Signature.getInstance("SHA256withECDSA");
        s.initSign(k);
        s.update(Files.readAllBytes(Paths.get(a[2])));
        Files.write(Paths.get(a[3]), (hex(s.sign()) + "\n").getBytes("US-ASCII"));
        break;
      }
      case "verify": {
        PublicKey k = KeyFactory.getInstance("EC").generatePublic(new X509EncodedKeySpec(Files.readAllBytes(Paths.get(a[1]))));
        Signature s = Signature.getInstance("SHA256withECDSA");
        s.initVerify(k);
        s.update(Files.readAllBytes(Paths.get(a[2])));
        boolean ok = s.verify(unhex(new String(Files.readAllBytes(Paths.get(a[3])), "US-ASCII")));
        System.out.println(ok ? "signature ok" : "SIGNATURE BAD");
        if (!ok) System.exit(1);
        break;
      }
      default: throw new IllegalArgumentException("genkey | sign | verify");
    }
  }
}
