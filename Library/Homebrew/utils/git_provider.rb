# typed: true
# frozen_string_literal: true

require "utils/github"
require "utils/gitcode"

# A module that provides a unified interface for Git hosting providers (GitHub, GitCode, etc.)
# This allows bump-formula-pr and bump commands to work with different Git hosting services.
#
# @api internal
module GitProvider
  class << self
    # Determines which provider to use based on the tap's remote URL
    def for_tap(tap)
      return GitHub if tap.nil?

      remote_url = tap.remote || ""

      if remote_url.include?("gitcode.com")
        GitCode
      else
        GitHub
      end
    end

    def for_remote(remote_url)
      if remote_url.to_s.include?("gitcode.com")
        GitCode
      else
        GitHub
      end
    end
  end

end
