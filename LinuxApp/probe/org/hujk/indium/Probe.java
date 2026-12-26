package org.hujk.indium;

import java.util.function.Predicate;
import java.util.regex.Pattern;

/**
 * Does what a user would, without a window: the steps are in the property "probe", one per line.
 *   send NAME JSON      what a screen sends
 *   wait SCREEN REGEX   until the screen shows it (30 seconds at most)
 *   say SCREEN REGEX    writes what the first group matches
 *   sleep MILLISECONDS
 * "$1" in a later step is what the last `wait` or `say` found in its first group.
 */
public final class Probe {
    private static String found = "";

    private static String look(String screen, String pattern) {
        var match = Pattern.compile(pattern, Pattern.DOTALL).matcher(Core.shown.getOrDefault("show/" + screen, ""));
        if (!match.find()) return null;
        return match.groupCount() > 0 ? match.group(1) : "";
    }

    public static void main(String[] none) throws Exception {
        Core.send("began", "{}");
        for (var line : System.getenv("PROBE").split("\n")) {
            var words = line.strip().replace("$1", found).split(" ", 3);
            switch (words[0]) {
                case "send" -> Core.send(words[1], words.length > 2 ? words[2] : "{}");
                case "sleep" -> Thread.sleep(Long.parseLong(words[1]));
                case "wait", "say" -> {
                    String here = null;
                    for (int i = 0; i < 600 && (here = look(words[1], words[2])) == null; i++) Thread.sleep(50);
                    if (here == null) {
                        System.out.println("NOT SEEN " + line.strip() + "\n  " + Core.shown.get("show/" + words[1]));
                        return;
                    }
                    if (!here.isEmpty()) found = here;
                    System.out.println((words[0].equals("say") ? "says " : "seen ") + words[1] + " " + (here.isEmpty() ? words[2] : here));
                }
                case "" -> {}
                default -> System.out.println("what is " + line);
            }
        }
        System.out.println("done");
    }
}
