# typed: strict
# frozen_string_literal: true

module OS
  module Linux
    module SimulateSystem
      module ClassMethods
        sig { returns(T.nilable(Symbol)) }
        def os
          @os ||= T.let(nil, T.nilable(Symbol))
          if @os.blank? && Homebrew::EnvConfig.simulate_macos_on_linux?
            return MacOSVersion.new(HOMEBREW_MACOS_NEWEST_SUPPORTED).to_sym
          end

          @os
        end

        sig { returns(T::Boolean) }
        def simulating_or_running_on_linux?
          os.blank? || os == :linux || os == :ohos
        end

        sig { returns(Symbol) }
        def current_os
          os || :linux
        end

        sig { returns(Utils::Bottles::Tag) }
        def current_tag
          tag_os = current_os
          tag_os = :ohos if tag_os == :linux && OS.ohos?
          Utils::Bottles::Tag.new(system: tag_os, arch: current_arch)
        end
      end
    end
  end
end

Homebrew::SimulateSystem.singleton_class.prepend(OS::Linux::SimulateSystem::ClassMethods)
