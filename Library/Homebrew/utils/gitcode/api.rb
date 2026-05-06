# typed: strict
# frozen_string_literal: true

require "system_command"
require "utils/output"

module GitCode
  sig { params(scopes: T::Array[String]).returns(String) }
  def self.pat_blurb(scopes = ALL_SCOPES)
    require "utils/formatter"
    require "utils/shell"
    <<~EOS
      Create a GitCode personal access token:
        #{Formatter.url(
          "https://gitcode.com/setting/token-classic",
        )}
      #{Utils::Shell.set_variable_in_profile("HOMEBREW_GITCODE_API_TOKEN", "your_token_here")}
    EOS
  end

  API_URL = "https://api.gitcode.com/api/v5"
  API_MAX_PAGES = 50
  private_constant :API_MAX_PAGES
  API_MAX_ITEMS = 5000
  private_constant :API_MAX_ITEMS
  PAGINATE_RETRY_COUNT = 3
  private_constant :PAGINATE_RETRY_COUNT

  CREATE_ISSUE_FORK_OR_PR_SCOPES = T.let(["repo"].freeze, T::Array[String])
  ALL_SCOPES = T.let(CREATE_ISSUE_FORK_OR_PR_SCOPES.freeze, T::Array[String])
  private_constant :ALL_SCOPES
  GITCODE_PERSONAL_ACCESS_TOKEN_REGEX = /^[a-f0-9]{40}$/
  private_constant :GITCODE_PERSONAL_ACCESS_TOKEN_REGEX

  # Helper functions for accessing the GitCode API.
  #
  # @api internal
  module API
    extend SystemCommand::Mixin
    extend Utils::Output::Mixin

    # Generic API error.
    class Error < RuntimeError
      include Utils::Output::Mixin

      sig { returns(T.nilable(String)) }
      attr_reader :gitcode_message

      sig { params(message: T.nilable(String), gitcode_message: String).void }
      def initialize(message = nil, gitcode_message = T.unsafe(nil))
        @gitcode_message = T.let(gitcode_message, T.nilable(String))
        super(message)
      end
    end

    # Error when the requested URL is not found.
    class HTTPNotFoundError < Error
      sig { params(gitcode_message: String).void }
      def initialize(gitcode_message)
        super(nil, gitcode_message)
      end
    end

    # Error when the API rate limit is exceeded.
    class RateLimitExceededError < Error
      sig { params(gitcode_message: String, reset: Integer).void }
      def initialize(gitcode_message, reset:)
        @reset = reset
        new_pat_message = ", or:\n#{GitCode.pat_blurb}" if API.credentials.blank?
        message = <<~EOS
          GitCode API Error: #{gitcode_message}
          Rate limit exceeded.
          Try again in #{pretty_ratelimit_reset}#{new_pat_message}
        EOS
        super(message, gitcode_message)
      end

      sig { returns(Integer) }
      attr_reader :reset

      sig { returns(String) }
      def pretty_ratelimit_reset
        pretty_duration(Time.at(@reset) - Time.now)
      end
    end

    NO_CREDENTIALS_MESSAGE = T.let(<<~MESSAGE.freeze, String)
      No GitCode credentials found in the environment.
      #{GitCode.pat_blurb}
    MESSAGE

    # Error when authentication fails.
    class AuthenticationFailedError < Error
      sig { params(credentials_type: Symbol, gitcode_message: String).void }
      def initialize(credentials_type, gitcode_message)
        message = "GitCode API Error: #{gitcode_message}\n"
        message << case credentials_type
        when :env_token
          <<~EOS
            `$HOMEBREW_GITCODE_API_TOKEN` may be invalid or expired; check:
              https://gitcode.com/setting/token-classic
          EOS
        when :none
          NO_CREDENTIALS_MESSAGE
        end
        super message.freeze, gitcode_message
      end
    end

    # Error when the user has no GitCode API credentials set at all.
    class MissingAuthenticationError < Error
      sig { void }
      def initialize
        super NO_CREDENTIALS_MESSAGE
      end
    end

    # Error when the API returns a validation error.
    class ValidationFailedError < Error
      sig { params(gitcode_message: String, errors: T::Array[String]).void }
      def initialize(gitcode_message, errors)
        gitcode_message = "#{gitcode_message}: #{errors}" unless errors.empty?

        super(gitcode_message, gitcode_message)
      end
    end

    ERRORS = T.let([
      AuthenticationFailedError,
      HTTPNotFoundError,
      RateLimitExceededError,
      Error,
      JSON::ParserError,
    ].freeze, T::Array[T.any(T.class_of(Error), T.class_of(JSON::ParserError))])

    sig { returns(T.nilable(String)) }
    def self.credentials
      @credentials ||= T.let(nil, T.nilable(String))
      @credentials ||= Homebrew::EnvConfig.gitcode_api_token.presence
    end

    sig { returns(Symbol) }
    def self.credentials_type
      if Homebrew::EnvConfig.gitcode_api_token.present?
        :env_token
      else
        :none
      end
    end

    CREDENTIAL_NAMES = T.let({
      env_token: "HOMEBREW_GITCODE_API_TOKEN",
    }.freeze, T::Hash[Symbol, String])

    # Given an API response from GitCode, warn the user if their credentials
    # have insufficient permissions.
    sig { params(response_headers: T::Hash[String, String], needed_scopes: T::Array[String]).void }
    def self.credentials_error_message(response_headers, needed_scopes)
      return if response_headers.empty?

      scopes = response_headers["x-accepted-oauth-scopes"].to_s.split(", ").presence
      needed_scopes = Set.new(scopes || needed_scopes)
      credentials_scopes = response_headers["x-oauth-scopes"]
      return if needed_scopes.subset?(Set.new(credentials_scopes.to_s.split(", ")))

      gitcode_permission_link = GitCode.pat_blurb(needed_scopes.to_a)
      needed_scopes = needed_scopes.to_a.join(", ").presence || "none"
      credentials_scopes = "none" if credentials_scopes.blank?

      what = CREDENTIAL_NAMES.fetch(credentials_type)
      @credentials_error_message ||= T.let(begin
        error_message = <<~EOS
          Your #{what} credentials do not have sufficient scope!
          Scopes required: #{needed_scopes}
          Scopes present:  #{credentials_scopes}
          #{gitcode_permission_link}
        EOS
        onoe error_message
        error_message
      end, T.nilable(String))
    end

    sig {
      params(
        url:              T.any(String, URI::Generic),
        data:             T::Hash[Symbol, T.untyped],
        data_binary_path: String,
        request_method:   Symbol,
        scopes:           T::Array[String],
        parse_json:       T::Boolean,
        _block:           T.nilable(
          T.proc
                          .params(data: T::Hash[String, T.untyped])
                          .returns(T.untyped),
        ),
      ).returns(T.untyped)
    }
    def self.open_rest(url, data: T.unsafe(nil), data_binary_path: T.unsafe(nil), request_method: T.unsafe(nil),
                       scopes: [].freeze, parse_json: true, &_block)
      # This is a no-op if the user is opting out of using the GitCode API.
      return block_given? ? yield({}) : {} if Homebrew::EnvConfig.no_gitcode_api?

      args = ["--header", "Accept: application/json", "--write-out", "\n%{http_code}"]

      token = credentials
      # GitCode uses access_token as query parameter or Authorization header
      if credentials_type != :none && token.present?
        args += ["--header", "Authorization: Bearer #{token}"]
      end

      require "tempfile"
      data_tmpfile = nil
      if data
        begin
          data = JSON.pretty_generate data
          data_tmpfile = Tempfile.new("gitcode_api_post", HOMEBREW_TEMP)
        rescue JSON::ParserError => e
          raise Error, "Failed to parse JSON request:\n#{e.message}\n#{data}", e.backtrace
        end
      end

      if data_binary_path.present?
        args += ["--data-binary", "@#{data_binary_path}"]
        args += ["--header", "Content-Type: application/gzip"]
      elsif data
          args += ["--header", "Content-Type: application/json"]
      end

      headers_tmpfile = Tempfile.new("gitcode_api_headers", HOMEBREW_TEMP)
      begin
        if data_tmpfile
          data_tmpfile.write data
          data_tmpfile.close
          args += ["--data", "@#{data_tmpfile.path}"]

          args += ["--request", request_method.to_s] if request_method
        end

        args += ["--dump-header", T.must(headers_tmpfile.path)]

        require "utils/curl"
        result = Utils::Curl.curl_output("--location", url.to_s, *args, secrets: [token].compact)
        output, _, http_code = result.stdout.rpartition("\n")
        output, _, http_code = output.rpartition("\n") if http_code == "000"
        headers = headers_tmpfile.read
      ensure
        if data_tmpfile
          data_tmpfile.close
          data_tmpfile.unlink
        end
        headers_tmpfile.close
        headers_tmpfile.unlink
      end

      begin
        if !http_code.start_with?("2") || !result.status.success?
          raise_error(output, result.stderr, http_code, headers || "", scopes)
        end

        return if http_code == "204" # No Content

        output = JSON.parse output if parse_json
        if block_given?
          yield output
        else
          output
        end
      rescue JSON::ParserError => e
        raise Error, "Failed to parse JSON response\n#{e.message}", e.backtrace
      end
    end

    sig {
      params(
        url:                     T.any(String, URI::Generic),
        additional_query_params: String,
        per_page:                Integer,
        scopes:                  T::Array[String],
        _block:                  T.proc
                                 .params(result: T.untyped, page: Integer)
                                 .returns(T.untyped),
      ).void
    }
    def self.paginate_rest(url, additional_query_params: T.unsafe(nil), per_page: 50, scopes: [].freeze, &_block)
      (1..API_MAX_PAGES).each do |page|
        retry_count = 1
        result = begin
          API.open_rest("#{url}?per_page=#{per_page}&page=#{page}&#{additional_query_params}", scopes:)
        rescue Error
          if retry_count < PAGINATE_RETRY_COUNT
            retry_count += 1
            retry
          end

          raise
        end
        break if result.blank?

        yield(result, page)
      end
    end

    sig {
      params(
        output:    String,
        errors:    String,
        http_code: String,
        headers:   String,
        scopes:    T::Array[String],
      ).void
    }
    def self.raise_error(output, errors, http_code, headers, scopes)
      json = begin
        JSON.parse(output)
      rescue
        nil
      end
      message = json&.[]("message") || "curl failed! #{errors}"

      meta = {}
      headers.lines.each do |l|
        key, _, value = l.delete(":").partition(" ")
        key = key.downcase.strip
        next if key.empty?

        meta[key] = value.strip
      end

      credentials_error_message(meta, scopes)

      case http_code
      when "401"
        raise AuthenticationFailedError.new(credentials_type, message)
      when "403"
        if meta.fetch("x-ratelimit-remaining", 1).to_i <= 0
          reset = meta.fetch("x-ratelimit-reset", Time.now.to_i + 3600).to_i
          raise RateLimitExceededError.new(message, reset:)
        end

        raise AuthenticationFailedError.new(credentials_type, message)
      when "404"
        raise MissingAuthenticationError if credentials_type == :none && scopes.present?

        raise HTTPNotFoundError, message
      when "422"
        errors = json&.[]("errors") || []
        raise ValidationFailedError.new(message, errors)
      else
        raise Error, message
      end
    end
  end
end
