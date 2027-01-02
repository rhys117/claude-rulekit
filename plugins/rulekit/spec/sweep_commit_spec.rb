# A command that edits a file and commits it leaves nothing dirty behind, so
# the sweep has to read the commit as well as the working tree.

RSpec.describe 'the post-write sweep after a commit' do
  let(:project) { Project.new }

  after { project.cleanup }

  before do
    project.git_init
    project.write('.gitignore', "tmp\n")
    project.rules('write.yml', <<~YAML)
      no_default_scope:
        type: block
        files: ["app/models/**/*.rb"]
        pattern: 'default_scope'
        context: Scope at the call site.
    YAML
    project.write('app/models/kept.rb', "class Kept\n  default_scope { old }\nend\n")
    project.git_commit_all('base')
    project.sweep({ session_id: 's' }, '--bootstrap')
  end

  def break_rule
    project.write('app/models/sneaky.rb', "class Sneaky\n  default_scope { all }\nend\n")
  end

  it 'catches an edit committed by the command that made it, once' do
    break_rule
    project.git_commit_all('sneaky')

    expect(project.sweep(project.bash('sed -i x app/models/sneaky.rb && git commit -qam sneaky'))).to fire('no_default_scope')
    expect(project.sweep(project.bash('git commit --allow-empty -m next'))).to be_silent
  end

  it 'scans only the lines the commit added' do
    project.append('app/models/kept.rb', "# more\n")
    project.git_commit_all('more')

    expect(project.sweep(project.bash('echo >> app/models/kept.rb; git -C . commit -am more'))).to be_silent
  end

  it 'does not repeat what it said before the commit' do
    break_rule
    expect(project.sweep(project.bash('cat > app/models/sneaky.rb'))).to fire('no_default_scope')

    project.git_commit_all('sneaky')
    expect(project.sweep(project.bash('git commit -am sneaky'))).to be_silent
  end

  it 'does not re-check a Write the pre-write hook already saw' do
    break_rule
    project.sweep(project.write_event(project.path('app/models/sneaky.rb'), 'default_scope { all }'))

    project.git_commit_all('sneaky')
    expect(project.sweep(project.bash('git commit -am sneaky'))).to be_silent
  end

  it 'leaves commits that a command only fetched alone, then and later' do
    break_rule
    project.git_commit_all('from a colleague')

    expect(project.sweep(project.bash('gh pr checkout 12'))).to be_silent
    expect(project.sweep(project.bash('git commit --allow-empty -m mine'))).to be_silent
  end

  it 'reads commits from the worktree the session moved into, not its older history' do
    break_rule
    project.git_commit_all('before the worktree')
    worktree = project.worktree
    in_worktree = ->(command) { project.sweep(project.bash(command).merge(cwd: worktree)) }

    expect(in_worktree.call('git commit --allow-empty -m first')).to be_silent

    File.write(File.join(worktree, 'app/models/fresh.rb'), "default_scope { all }\n")
    system('git', '-C', worktree, 'add', '-A', exception: true)
    system('git', '-C', worktree, '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', 'fresh', exception: true)
    expect(in_worktree.call('git commit -am fresh')).to fire('no_default_scope')
  end
end
