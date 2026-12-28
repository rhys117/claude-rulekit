require 'digest'
require 'fileutils'
require 'json'
require 'pathname'
require_relative 'checkout_path'
require_relative 'judge_log'
require_relative 'working_tree'

# The checkouts a turn works in, for the Stop hook.
#
# A session often stays in the checkout it started in and edits linked
# worktrees by path, so neither CLAUDE_PROJECT_DIR nor the session's cwd says
# where the code went. track-worktrees.rb reports each tool call here instead,
# and a worktree one of them names (or runs in) is recorded before the call
# writes to it. Only worktrees of the project's own repository count: another
# repository has its own rules.
#
# The project's own state sits directly in the session dir; each worktree's in
# worktrees/<hash of its path>/.
class TurnCheckouts
  # One checkout and what is remembered about it: `turn-base`, the commit the
  # turn started from, and `turn-snapshots`, the content last seen.
  class Checkout
    attr_reader :path, :snapshots

    def initialize(path, state_dir)
      @path = path
      @state_dir = state_dir
      @snapshots = WorkingTree::Snapshots.new(File.join(state_dir, 'turn-snapshots'))
    end

    def base_file
      File.join(@state_dir, 'turn-base')
    end

    def recorded?
      File.exist?(base_file)
    end

    # Re-read on every pass, so a turn's Stops agree.
    def since
      base = recorded? ? File.read(base_file).strip : ''
      base.empty? ? nil : base
    end

    def start_from(commit)
      FileUtils.mkdir_p(@state_dir)
      File.write(base_file, commit.to_s)
    end

    def start_from_head
      start_from(WorkingTree.git(@path, 'rev-parse', 'HEAD')&.strip)
    end

    # nil when git cannot read the checkout.
    def changes
      WorkingTree.moved_files(@path, @snapshots, since: since)
    end

    # Takes what is on disk now as already seen.
    def record_changes
      WorkingTree.each_addition(@path, @snapshots, changes || []) { nil }
      @snapshots.initialize!
    end
  end

  attr_reader :project

  def initialize(project_dir, session_dir)
    @project_dir = project_dir
    @session_dir = session_dir
    @worktrees_dir = File.join(session_dir, 'worktrees')
    @project = Checkout.new(project_dir, session_dir)
  end

  # Every recorded worktree that is still on disk.
  def worktrees
    Dir.glob(File.join(@worktrees_dir, '*', 'path')).sort.filter_map do |file|
      path = File.read(file)
      checkout = Checkout.new(path, File.dirname(file))
      checkout if checkout.recorded? && Dir.exist?(path)
    end
  end

  # Records the worktrees a tool call is about to touch, or has just created.
  def track(input)
    touched(input).each { |path| track_path(path) }
  end

  # Forgets the last turn's worktrees, so what happens to them between turns is
  # not pinned on the agent; the next call to touch one records it afresh. One
  # touched after that turn closed is kept: a background agent was still
  # working in it, and its edits have not been judged.
  def start_turn(closed_at)
    return if closed_at.nil?

    Dir.glob(File.join(@worktrees_dir, '*', 'touched')).each do |file|
      FileUtils.rm_rf(File.dirname(file)) if File.mtime(file) <= closed_at
    end
  end

  private

  def touched(input)
    tool_input = input['tool_input'].is_a?(Hash) ? input['tool_input'] : {}
    linked = linked_worktrees
    return [] if linked.empty?

    in_cwd = root(input['cwd'])
    file = tool_input['file_path'] || tool_input['notebook_path']
    named = if file
              [root(File.expand_path(file.to_s, input['cwd'] || @project_dir))]
            else
              text = (tool_input['command'] || JSON.generate(tool_input)).to_s
              mentioned(text, linked, input['cwd'] || @project_dir)
            end

    # An edit says exactly where it writes; anything else may write to its cwd.
    (file ? named : [in_cwd, *named]).compact.uniq & linked
  end

  # The other checkouts of the project's repository.
  def linked_worktrees
    own = root(@project_dir)
    WorkingTree.git(@project_dir, 'worktree', 'list', '--porcelain').to_s
               .lines(chomp: true).filter_map { |line| line.delete_prefix('worktree ') if line.start_with?('worktree ') }
               .select { |path| Dir.exist?(path) }
               .map { |path| File.realpath(path) } - [own]
  end

  # Longest first, and each match taken out of the text, so a worktree nested
  # in another checkout does not count as a mention of the outer one.
  def mentioned(text, paths, cwd)
    paths.sort_by { |path| -path.length }.select do |path|
      pattern = /(?<![\w.\/-])(?:#{spellings(path, cwd).map { |s| Regexp.escape(s) }.join('|')})(?![\w-]|\.\w)/
      found = text.match?(pattern)
      text = text.gsub(pattern, '') if found
      found
    end
  end

  # How a command might write `path`: absolute, from home, or from the cwd.
  def spellings(path, cwd)
    home = Dir.home
    from_home = path.start_with?("#{home}/") ? path.delete_prefix(home) : nil
    relative = Pathname.new(path).relative_path_from(CheckoutPath.root_for(cwd) ? File.realpath(cwd) : cwd).to_s
    [path, *(["~#{from_home}", "$HOME#{from_home}", "${HOME}#{from_home}"] if from_home),
     (relative unless relative == '.')].compact
  end

  def track_path(path)
    dir = File.join(@worktrees_dir, Digest::SHA256.hexdigest(path))
    FileUtils.mkdir_p(dir)

    # Calls run in parallel: the first records, and the rest wait for it, so
    # none of them writes before the record is complete.
    File.open(File.join(dir, 'lock'), 'w') do |lock|
      lock.flock(File::LOCK_EX)
      record_worktree(Checkout.new(path, dir), dir) unless File.exist?(File.join(dir, 'path'))
      FileUtils.touch(File.join(dir, 'touched'))
    end
  end

  # A worktree made during the turn is the turn's work from its first commit
  # on, even when the command that made it wrote to it as well.
  def record_worktree(checkout, dir)
    first_commit = created_this_turn_at(checkout.path)
    if first_commit
      checkout.start_from(first_commit)
      checkout.snapshots.initialize!
    else
      checkout.start_from_head
      checkout.record_changes
    end

    File.write(File.join(dir, 'path'), checkout.path)
    JudgeLog.append(@session_dir, event: 'record', worktree: checkout.path, since: checkout.since)
  end

  # The commit a worktree was created on, or nil when it is older than the turn.
  def created_this_turn_at(path)
    return nil unless @project.recorded?

    git_dir = WorkingTree.git(path, 'rev-parse', '--absolute-git-dir').to_s.strip
    created = File.join(git_dir, 'commondir') # written once, by `git worktree add`
    return nil unless File.exist?(created) && File.mtime(created) > File.mtime(@project.base_file)

    File.foreach(File.join(git_dir, 'logs', 'HEAD')).first.to_s.split[1]
  rescue Errno::ENOENT
    nil
  end

  def root(path)
    found = CheckoutPath.root_for(path)
    found && File.realpath(found)
  end
end
