# The Stop judge over linked worktrees. The session's cwd and CLAUDE_PROJECT_DIR
# both stay on the checkout it started in, and tool calls name the worktree by
# path, which is all the hooks have to go on.

RSpec.describe 'judge rules in a worktree the session edits by path' do
  before(:context) { @judge = FakeJudge.new }
  after(:context) { @judge.stop }

  let(:judge) { @judge }
  let(:project) { Project.new(env: { 'RULEKIT_JUDGE_URL' => judge.url }) }
  let(:worktree) { File.realpath(project.worktree) }
  let(:states) { judge.requests.map(&:state).join("\n") }

  before do
    judge.requests.clear
    project.rules('write.yml', <<~YAML)
      advisory:
        type: warn
        files: ["app/**/*"]
        judge:
          question: "Does this backfill?"
        context: Keep backfills out of app code.
    YAML
    project.write('app/base.rb', "class Base\nend\n")
    project.write('.gitignore', "tmp/\n")
    project.git_init
    project.git_commit_all('base')
  end

  after { project.cleanup }

  def put(root, relative, line)
    sleep Project::SETTLE if Project::SETTLE.positive?
    file = File.join(root, relative)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "#{line}\n", mode: 'a')
  end

  def git(root, *args)
    system('git', '-C', root, '-c', 'user.name=t', '-c', 'user.email=t@t', *args,
           out: File::NULL, err: File::NULL, exception: true)
  end

  def edit(root, relative, line, **options)
    payload = project.edit(File.join(root, relative), line).merge(cwd: project.root)
    project.tracked(payload, **options) { put(root, relative, line) }
  end

  def bash(command, cwd: project.root, &block)
    project.tracked(project.bash(command).merge(cwd: cwd), &block)
  end

  it 'judges an edit and names the file by its full path' do
    worktree
    project.record('s')
    expect(edit(worktree, 'app/x.rb', 'backfill')).to all(be_silent)

    out = project.stop('s')

    expect(out).to fire('advisory')
    expect(out.stdout).to include("#{worktree}/app/x.rb: Keep backfills")
    expect(judge.requests.size).to eq(1)
    expect(states).to start_with('File: app/x.rb')
    expect { project.stop('s') }.not_to(change { judge.requests.size })
  end

  it 'judges the project and the worktree in the same Stop' do
    worktree
    project.record('s')
    edit(project.root, 'app/same.rb', 'in project')
    edit(worktree, 'app/same.rb', 'in worktree')
    project.stop('s')

    expect(states).to include('in project').and include('in worktree')
  end

  it 'judges what the turn committed in the worktree' do
    worktree
    project.record('s')
    edit(worktree, 'app/x.rb', 'backfill')
    bash("git -C #{worktree} commit") do
      git(worktree, 'add', '-A')
      git(worktree, 'commit', '-qm', 'x')
    end
    project.stop('s')

    expect(states).to include('app/x.rb')
  end

  it 'leaves out what was in the worktree before the turn touched it' do
    put(worktree, 'app/old.rb', 'someone else')
    put(worktree, 'app/shared.rb', 'someone else')
    project.record('s')
    edit(worktree, 'app/shared.rb', 'backfill')
    project.stop('s')

    expect(states).to include('backfill')
    expect(states).not_to include('someone else')
  end

  it 'finds the worktree in a shell command, however it is written' do
    relative = Pathname.new(worktree).relative_path_from(File.realpath(project.root))
    home = File.dirname(worktree)

    { "cd #{worktree} && cat > app/a.rb" => 'a', "cat > #{relative}/app/b.rb" => 'b',
      "cat > ~/#{File.basename(worktree)}/app/c.rb" => 'c' }.each do |command, name|
      project.record(name)
      payload = project.bash(command, session: name).merge(cwd: project.root)
      project.tracked(payload, env: { 'HOME' => home }) { put(worktree, "app/#{name}.rb", 'backfill') }
      project.stop(name)

      expect(judge.requests.last&.state).to start_with("File: app/#{name}.rb"), command
    end
  end

  it 'judges a shell write when the session has moved into the worktree' do
    worktree
    project.record('s')
    bash('cat > app/x.rb', cwd: worktree) { put(worktree, 'app/x.rb', 'backfill') }
    project.stop('s')

    expect(states).to include('app/x.rb')
  end

  it 'judges a worktree that one command both created and wrote to' do
    project.record('s')
    path = File.join(File.realpath(Dir.mktmpdir('rulekit-new')), 'fresh')
    bash("git worktree add #{path} && cat > #{path}/app/x.rb") do
      git(project.root, 'worktree', 'add', '--detach', '-q', path)
      put(path, 'app/x.rb', 'backfill')
    end
    project.stop('s')

    expect(states).to include('app/x.rb')
    expect(states).not_to include('class Base')
  ensure
    FileUtils.rm_rf(File.dirname(path)) if path
  end

  it 'does not judge worktrees the turn never touched, or one whose name only starts the same' do
    project.record('s')
    put(worktree, 'app/x.rb', 'another session')
    bash("ls #{worktree}-other")
    bash('true')
    project.stop('s')

    expect(judge.requests).to be_empty
  end

  it 'ignores a checkout of another repository' do
    other = Project.new
    other.git_init
    project.record('s')
    edit(File.realpath(other.root), 'app/x.rb', 'backfill')
    project.stop('s')

    expect(judge.requests).to be_empty
  ensure
    other.cleanup
  end

  it 'leaves out edits the user made in the worktree between turns' do
    worktree
    project.record('s')
    edit(worktree, 'app/x.rb', 'first turn')
    project.stop('s')
    put(worktree, 'app/user.rb', 'by hand')
    project.record('s')
    edit(worktree, 'app/y.rb', 'second turn')
    project.stop('s')

    expect(judge.requests.size).to eq(2)
    expect(states).not_to include('by hand')
  end

  it 'keeps what a background agent wrote after the turn closed' do
    worktree
    project.record('s')
    edit(worktree, 'app/x.rb', 'first')
    project.stop('s')
    edit(worktree, 'app/y.rb', 'background')
    project.record('s')
    project.stop('s')

    expect(states).to include('background')
  end

  it 'keeps the worktree across a compaction' do
    worktree
    project.record('s')
    edit(worktree, 'app/x.rb', 'backfill')
    project.session_start('s', source: 'compact')
    project.stop('s')

    expect(states).to include('app/x.rb')
  end

  it 'records a worktree once when calls run in parallel' do
    worktree
    project.record('s')
    Array.new(4) { |n| Thread.new { edit(worktree, "app/p#{n}.rb", 'backfill') } }.each(&:join)
    project.stop('s')

    expect(judge.requests.size).to eq(4)
  end

  it 'carries on when the worktree is removed before Stop' do
    worktree
    project.record('s')
    edit(worktree, 'app/x.rb', 'backfill')
    git(project.root, 'worktree', 'remove', '--force', worktree)
    edit(project.root, 'app/main.rb', 'backfill')
    out = project.stop('s')

    expect(out.exit_code).to eq(0)
    expect(judge.requests.size).to eq(1)
  end

  it 'records nothing when no judge is configured' do
    worktree
    edit(worktree, 'app/x.rb', 'backfill', env: { 'RULEKIT_JUDGE_URL' => nil })

    expect(Dir).not_to exist(File.join(project.session_dir('s'), 'worktrees'))
  end
end
