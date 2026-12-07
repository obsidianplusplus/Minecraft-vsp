import java.lang.instrument.Instrumentation;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.Executor;
import java.util.concurrent.TimeUnit;

/** Build-only UI driver for the official demo, running in an isolated game directory. */
public final class DemoBakeDriver {
    private enum Stage { TITLE, LOADING, IN_WORLD, SAVING, DONE }

    private final Path readyFile;
    private final Path summaryFile;
    private Stage stage = Stage.TITLE;
    private String previousScreen = "";
    private long enteredAt;

    private DemoBakeDriver(Path output) {
        readyFile = output.resolve("demo-ready");
        summaryFile = output.resolve("summary.txt");
    }

    public static void premain(String output, Instrumentation instrumentation) {
        var driver = new DemoBakeDriver(Path.of(output));
        var thread = new Thread(() -> driver.run(instrumentation), "Disposable demo build driver");
        thread.setDaemon(true);
        thread.start();
    }

    private void run(Instrumentation instrumentation) {
        try {
            // Using the game's class loader keeps the test driver outside the baked classes.
            Class<?> clientType = awaitGameClass(instrumentation);
            while (stage != Stage.DONE) {
                Thread.sleep(900);
                Object client = clientType.getMethod("getInstance").invoke(null);
                if (!(client instanceof Executor gameThread)) continue;
                CompletableFuture.runAsync(() -> {
                    try {
                        tick(clientType, client);
                    } catch (Exception error) {
                        throw new IllegalStateException(error);
                    }
                }, gameThread).join();
            }
        } catch (Exception error) {
            System.err.println("[DEMO-BAKE] UI driver failed in " + stage);
            error.printStackTrace();
            System.exit(2);
        }
    }

    private static Class<?> awaitGameClass(Instrumentation instrumentation) throws InterruptedException {
        while (true) {
            for (Class<?> type : instrumentation.getAllLoadedClasses()) {
                if (type.getName().equals("net.minecraft.client.Minecraft")
                    && type.getClassLoader().getClass().getName().contains("KnotClassLoader")) {
                    return type;
                }
            }
            Thread.sleep(400);
        }
    }

    private void tick(Class<?> clientType, Object client) throws Exception {
        Object gui = clientType.getField("gui").get(client);
        if (gui == null) return;
        Object screen = gui.getClass().getMethod("screen").invoke(gui);
        String name = screen == null ? "none" : screen.getClass().getName();
        if (!previousScreen.equals(name)) {
            System.out.println("[DEMO-BAKE] screen=" + name);
            previousScreen = name;
        }
        switch (stage) {
            case TITLE -> {
                if (name.endsWith(".TitleScreen") && gui.getClass().getMethod("overlay").invoke(gui) == null
                    && pressDemoButton(clientType.getClassLoader(), screen)) {
                    stage = Stage.LOADING;
                }
            }
            case LOADING -> {
                if (clientType.getField("player").get(client) == null
                    || clientType.getField("level").get(client) == null) return;
                if (name.endsWith(".PopupScreen") || name.endsWith(".DemoIntroScreen")) {
                    screen.getClass().getMethod("onClose").invoke(screen);
                } else if (name.equals("none")) {
                    stage = Stage.IN_WORLD;
                    enteredAt = System.nanoTime();
                    System.out.println("[DEMO-BAKE] player entered the disposable demo world");
                }
            }
            case IN_WORLD -> {
                if (System.nanoTime() - enteredAt < TimeUnit.SECONDS.toNanos(12)) return;
                if (!Files.exists(readyFile)) Files.writeString(readyFile, "demo loaded\n");
                if (Files.isRegularFile(summaryFile)) {
                    stage = Stage.SAVING;
                    clientType.getMethod("disconnectWithSavingScreen").invoke(client);
                }
            }
            case SAVING -> {
                if (clientType.getMethod("getSingleplayerServer").invoke(client) == null) {
                    stage = Stage.DONE;
                    clientType.getMethod("stop").invoke(client);
                }
            }
            case DONE -> { }
        }
    }

    private static boolean pressDemoButton(ClassLoader loader, Object screen) throws Exception {
        Class<?> button = loader.loadClass("net.minecraft.client.gui.components.Button");
        Class<?> component = loader.loadClass("net.minecraft.network.chat.Component");
        Class<?> input = loader.loadClass("net.minecraft.client.input.InputWithModifiers");
        List<?> widgets = (List<?>) screen.getClass().getMethod("children").invoke(screen);
        for (Object widget : widgets) {
            if (!button.isInstance(widget)) continue;
            Object text = button.getMethod("getMessage").invoke(widget);
            String label = (String) component.getMethod("getString").invoke(text);
            if (label.toLowerCase(Locale.ROOT).contains("play demo")) {
                button.getMethod("onPress", input).invoke(widget, (Object) null);
                return true;
            }
        }
        return false;
    }
}
