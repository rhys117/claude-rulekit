#!/usr/bin/env ruby
# track-worktrees.rb - Note which linked worktrees a tool call touches.
#
# The Stop hook judges what the turn changed, and a session can change files in
# a git worktree without moving into it. This runs around every tool that can
# write: before the call, to record the worktree as it was, and after it, for a
# worktree the call itself created. See lib/turn_checkouts.rb.
#
# It never speaks and never blocks a call. A project without `judge:` rules, or
# a session with no judge configured, records nothing.

require 'json'
require_relative '../lib/abide_rubric'
require_relative '../lib/rules_runner'
require_relative '../lib/turn_checkouts'

project_dir = ENV['CLAUDE_PROJECT_DIR'].to_s
exit 0 if project_dir.empty?

begin
  input = JSON.parse($stdin.read)
  session_id = input['session_id'].to_s
  runner = RulesRunner.from_env(script_name: 'track-worktrees', project_dir: project_dir, session_id: session_id)
  exit 0 unless runner.judge_configured?

  rules = RulesRunner.enabled(AbideRubric.rules(project_dir).merge(RulesRunner.all_rules(project_dir, 'write')))
  exit 0 if runner.stop_rules(rules).empty?

  TurnCheckouts.new(project_dir, RulesRunner.session_dir(project_dir, session_id)).track(input)
rescue StandardError => e
  warn "[track-worktrees] #{e.class}: #{e.message}"
end
