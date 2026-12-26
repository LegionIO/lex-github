# frozen_string_literal: true

module Legion
  module Extensions
    module Github
      module Data
        def self.models_class(**) = Legion::Data::Model::Github
      end
    end
  end
end
