# frozen_string_literal: true

# Preserve the current Host require owner until its legacy definition is removed.
host = Gem.loaded_specs['legionio']
legacy = host && File.join(host.full_gem_path, 'lib/legion/workflow/github_eval.rb')
if legacy && File.file?(legacy) && File.expand_path(legacy) != File.expand_path(__FILE__)
  require legacy
else
  require 'legion/extensions/github/workflow/github_eval'

  module Legion
    module Workflow
      GithubEval = Legion::Extensions::Github::Workflow::GithubEval unless const_defined?(:GithubEval, false)
    end
  end
end
