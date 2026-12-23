defmodule Lemieux.TUI.ImagePasteTest do
  # Tool discovery uses the VM's PATH. The injected runner never accesses a clipboard.
  use ExUnit.Case, async: false
  alias Lemieux.TUI.ImagePaste

  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 1>>
  @empty {:error, "there is no image on the clipboard"}

  @tag :tmp_dir
  test "Wayland takes precedence and X11 is a fallback without a Wayland display", %{tmp_dir: dir} do
    old = System.fetch_env!("PATH")
    on_exit(fn -> System.put_env("PATH", old) end)
    System.put_env("PATH", dir <> ":" <> old)

    for name <- ["wl-paste", "xclip"] do
      path = Path.join(dir, name)
      File.write!(path, "#!/bin/sh\nexit 1\n")
      File.chmod!(path, 0o700)
    end

    both = %{"WAYLAND_DISPLAY" => "wayland-1", "DISPLAY" => ":1"}
    wayland = fn "wl-paste", ["--no-newline", "--type", "image/png"], [] -> {@png, 0} end
    assert {:ok, @png} = ImagePaste.capture(os: {:unix, :linux}, env: both, runner: wayland)

    env = Map.delete(both, "WAYLAND_DISPLAY")

    for {response, expected} <- [
          {{@png, 0}, {:ok, @png}},
          {{"", 0}, @empty},
          {{"no clipboard", 1}, @empty},
          {{"text", 0}, {:error, "the clipboard did not hold a PNG image"}},
          {{@png <> :binary.copy("a", 4_000_000), 0},
           {:error, "the clipboard image is 4 MB; the limit is 3.5 MB"}}
        ] do
      x11 = fn "xclip", ["-selection", "clipboard", "-t", "image/png", "-o"], [] -> response end
      assert ImagePaste.capture(os: {:unix, :linux}, env: env, runner: x11) == expected
    end
  end

  test "native clipboard readers remove their temporary file after success or failure" do
    for {os, executable, pattern} <- [
          {{:unix, :darwin}, "osascript", ~r/POSIX file "([^"]+)"/},
          {{:win32, :nt}, "powershell", ~r/Save\('([^']+)'/}
        ],
        reply <- ["ok", "none"] do
      runner = fn ^executable, args, [stderr_to_stdout: true] ->
        [_, file] = Regex.run(pattern, Enum.join(args, " "))
        assert Path.dirname(file) == Path.expand(System.tmp_dir!())
        assert Path.basename(file) =~ ~r/^lmx-clipboard-\d+\.png$/
        File.write!(file, @png, [:exclusive])
        send(self(), {:clipboard_file, file})
        {reply <> "\n", 0}
      end

      expected = if reply == "ok", do: {:ok, @png}, else: @empty
      assert expected == ImagePaste.capture(os: os, env: %{}, runner: runner)
      assert_received {:clipboard_file, path}
      refute File.exists?(path)
    end
  end

  test "native clipboard failures preserve the diagnostic and handle a missing export" do
    assert {:error, "osascript could not read the clipboard: denied"} =
             ImagePaste.capture(
               os: {:unix, :darwin},
               env: %{},
               runner: fn _, _, _ -> {"denied\n", 1} end
             )

    assert @empty ==
             ImagePaste.capture(os: {:win32, :nt}, env: %{}, runner: fn _, _, _ -> {"ok", 0} end)
  end
end
