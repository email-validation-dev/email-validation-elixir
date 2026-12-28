defmodule EmailValidation.Internal.PartFile do
  @moduledoc false
  # `Bulk.download/4`'s own partial file, `<path>.<job id>.<shape>.part`, never written through a link:
  #
  #   - anything but a regular file at its name (a symbolic link, a directory, a FIFO) is refused before any request
  #     and left there;
  #   - only a partial file this user owns with no other name (one hard link) is continued; any other file there is
  #     replaced (its name removed: a link itself, never what it points to), never appended to;
  #   - a new one is created by the call alone (`:exclusive`, i.e. `O_CREAT | O_EXCL`, which fails on any name that
  #     exists, a link included) and set to `0600` before any byte is written; a continued one left by an older
  #     version is set to `0600` too;
  #   - every step checks it is still that same file (device and inode, one name, length): its name just before it
  #     is opened to continue, the open file (`fstat`) before any byte is written and before it is closed, and its
  #     name again before the move.
  #
  # OTP has no `O_NOFOLLOW` and sets permissions only by name. So a continued partial file is opened by name right
  # after a check of that name, and a permission change is made by name right after a check of that name, then
  # checked on the open file. A link put at the name in that moment can make the open create an empty file where it
  # points, but nothing is ever written there: the open file is checked first; a FIFO put there makes the open wait for
  # a reader (OTP has no `O_NONBLOCK`). A link put there before the permission change gets that change on its target;
  # the open file is checked afterwards and the call fails. The user id comes from a file this
  # module creates once in the system temp folder (OTP does not report it); if that fails, no partial file is
  # continued. Windows has no POSIX owners or permission bits: there a partial file is continued without the owner
  # check, keeps default permissions, and no device or inode is compared (OTP reports none that both checks agree on).

  defstruct [:fd, :path, :identity]

  @type t :: %__MODULE__{fd: :file.io_device(), path: Path.t(), identity: term()}

  # thrown as `Bulk`'s file error: {:error, %Error{kind: :invalid_request, status: 0, cause: reason}}
  defp fail(reason), do: throw({EmailValidation.Bulk, :file_error, reason})

  @doc false
  # The partial file at `part`, checked without following a link before any request: {:ok, nil} when nothing is
  # there, {:ok, stat}, or {:error, :not_a_regular_file} for a link, directory or other non-file.
  @spec find(Path.t()) :: {:ok, File.Stat.t() | nil} | {:error, atom()}
  def find(part) do
    case File.lstat(part) do
      {:ok, %File.Stat{type: :regular} = stat} -> {:ok, stat}
      {:ok, %File.Stat{}} -> {:error, :not_a_regular_file}
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  # Whether a partial file `find/1` returned may be continued: one name only, and (not on Windows) this user's.
  @spec continuable?(File.Stat.t()) :: boolean()
  def continuable?(%File.Stat{links: links, uid: uid}) do
    links == 1 and (windows?() or (uid != nil and uid == user()))
  end

  @doc false
  # A new partial file of this call's own, set to 0600 before any byte is written: whatever is at the name is removed
  # first (a link itself), and the exclusive create fails rather than open a name that came back.
  @spec create!(Path.t()) :: t()
  def create!(part) do
    case File.lstat(part) do
      {:error, :enoent} -> :ok
      {:ok, _stat} -> with({:error, reason} when reason != :enoent <- File.rm(part), do: fail(reason))
      {:error, reason} -> fail(reason)
    end

    fd = open!(part, [:exclusive, :binary, :raw])
    file = %__MODULE__{fd: fd, path: part, identity: nil}

    guarded(file, fn ->
      stat = fstat!(file)
      unless stat.type == :regular and stat.links == 1 and stat.size == 0, do: fail(:replaced_during_download)
      file = %{file | identity: identity(stat)}
      tighten!(file, stat, 0o600)
      file
    end)
  end

  @doc false
  # The partial file `found` by `find/1`, opened to continue it: only the very file checked (same device and inode,
  # one name, same length), set to 0600.
  @spec continue!(Path.t(), File.Stat.t()) :: t()
  def continue!(part, %File.Stat{} = found) do
    file = %__MODULE__{fd: nil, path: part, identity: identity(found)}
    check_name!(file, found.size)
    file = %{file | fd: open!(part, [:append, :binary, :raw])}

    guarded(file, fn ->
      stat = fstat!(file)

      unless same?(file, stat) and stat.size == found.size,
        do: fail(:replaced_during_download)

      # a partial file left by an older version: readable by its owner only from now on
      tighten!(file, stat, 0o600)
      file
    end)
  end

  @doc false
  @spec write!(t(), iodata()) :: :ok
  def write!(%__MODULE__{fd: fd}, chunk) do
    case :file.write(fd, chunk) do
      :ok -> :ok
      {:error, reason} -> fail(reason)
    end
  end

  @doc false
  # The open file's length (still the same file).
  @spec size!(t()) :: non_neg_integer()
  def size!(file) do
    guarded(file, fn ->
      stat = fstat!(file)
      unless same?(file, stat), do: fail(:replaced_during_download)
      stat.size
    end)
  end

  @doc false
  # After the body: still the file this call wrote or checked, `length` bytes long; it gets the permission bits of a
  # file at `path` (a new file there stays 0600), is closed, checked by name once more and moved onto `path`.
  @spec finish!(t(), Path.t(), non_neg_integer()) :: :ok
  def finish!(file, path, length) do
    guarded(file, fn ->
      stat = fstat!(file)
      unless same?(file, stat) and stat.size == length, do: fail(:replaced_during_download)

      with false <- windows?(),
           {:ok, %File.Stat{type: :regular, mode: mode}} <- File.stat(path) do
        # the permission bits only: never a setuid, setgid or sticky bit
        tighten!(file, stat, Bitwise.band(mode, 0o777))
      end
    end)

    close!(file)
    check_name!(file, length)
    with {:error, reason} <- File.rename(file.path, path), do: fail(reason)
    :ok
  end

  @doc false
  # Closes the file, ignoring a failure (the error being returned is the one that counts).
  @spec close(t()) :: :ok
  def close(%__MODULE__{fd: fd}) do
    _ = File.close(fd)
    :ok
  end

  defp close!(%__MODULE__{fd: fd}) do
    with {:error, reason} <- File.close(fd), do: fail(reason)
  end

  # Runs `fun`; the file is closed if it throws or raises.
  defp guarded(file, fun) do
    fun.()
  catch
    kind, reason ->
      close(file)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # Sets the permission bits of the open file to `bits` (not on Windows): by name, right after checking the name is
  # still this file, then checked on the open file.
  defp tighten!(file, stat, bits) do
    if not windows?() and Bitwise.band(stat.mode, 0o7777) != bits do
      check_name!(file, stat.size)
      with {:error, reason} <- File.chmod(file.path, bits), do: fail(reason)
      unless Bitwise.band(fstat!(file).mode, 0o7777) == bits, do: fail(:replaced_during_download)
    end

    :ok
  end

  # The name still holds this very file (never a link), `size` bytes long.
  defp check_name!(file, size) do
    case File.lstat(file.path) do
      {:ok, stat} -> unless same?(file, stat) and stat.size == size, do: fail(:replaced_during_download)
      {:error, _reason} -> fail(:replaced_during_download)
    end
  end

  defp same?(file, %File.Stat{} = stat),
    do: stat.type == :regular and stat.links == 1 and identity(stat) == file.identity

  # On Windows OTP reports no file index (inode 0) and takes the device from a path: the name given (`File.lstat`)
  # or the open file's final path (`:file.read_file_info/2` on the handle), which differ for a mapped network or
  # subst drive or a junction to another volume. So nothing is compared there.
  defp identity(%File.Stat{major_device: major, minor_device: minor, inode: inode}) do
    if windows?(), do: :windows, else: {major, minor, inode}
  end

  defp fstat!(%__MODULE__{fd: fd}) do
    case :file.read_file_info(fd, time: :posix) do
      {:ok, info} -> File.Stat.from_record(info)
      {:error, reason} -> fail(reason)
    end
  end

  defp open!(path, modes) do
    case File.open(path, modes) do
      {:ok, fd} -> fd
      {:error, reason} -> fail(reason)
    end
  end

  defp windows?, do: match?({:win32, _}, :os.type())

  # This process's user id: the owner of a file created for it once in the system temp folder (nil if that fails).
  # A test may set another one in its own process (`:email_validation_user_for_tests`).
  defp user do
    case Process.get(:email_validation_user_for_tests) do
      nil -> cached_user()
      uid -> uid
    end
  end

  defp cached_user do
    case :persistent_term.get({__MODULE__, :user}, :unknown) do
      :unknown ->
        uid = probe_user()
        :persistent_term.put({__MODULE__, :user}, uid)
        uid

      uid ->
        uid
    end
  end

  defp probe_user do
    with dir when is_binary(dir) <- System.tmp_dir(),
         name = Path.join(dir, ".email-validation-uid-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)),
         {:ok, fd} <- File.open(name, [:exclusive, :raw]) do
      try do
        case :file.read_file_info(fd) do
          {:ok, info} -> File.Stat.from_record(info).uid
          {:error, _reason} -> nil
        end
      after
        File.close(fd)
        File.rm(name)
      end
    else
      _ -> nil
    end
  end
end
